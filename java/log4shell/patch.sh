#!/bin/bash
# Build-time patch for CVE-2021-44228 (Log4Shell) on Java 8 and Java 11 images. Builds
# /opt/log4shell/agent.jar and wraps every java launcher under /opt to load it, neutralizing unshaded
# org.apache.logging.log4j.core.lookup.JndiLookup across Log4j 2.x releases without touching server
# files (see Agent.java). JAVA_TOOL_OPTIONS or the startup command would show in the console. Note: a
# child process launched directly via /proc/self/exe (java.real) bypasses the wrapper. Fails the build
# unless a launcher was wrapped, including every JDK passed as an argument.
#
# Usage: patch.sh [JDK...]: the JDKs given also get com.sun.jndi.ldap.object.trustSerialData=false.
# The pre-8u321/11.0.14 ModLauncher fallback JDKs in /opt/java/legacy will never be updated and
# deserialize any Java object an LDAP server returns to a JNDI lookup, which is RCE when a gadget is on
# the classpath. They only read the switch as a system property (java.security and net.properties are
# ignored).
set -euo pipefail
src=/tmp/log4shell
work=$(mktemp -d /tmp/log4shell-build.XXXXXX)
trap 'rm -rf "$work"' EXIT

# Compile as Java 8 bytecode so the same agent loads on both Java 8 and Java 11 JDKs.
agent=/opt/log4shell/agent.jar
if [ ! -f "$agent" ]; then
	mkdir -p "$work/classes" /opt/log4shell
	javac -source 8 -target 8 -Xlint:-options -d "$work/classes" \
		"$src/Agent.java" "$src/JndiLookup.java" "$src/LogEvent.java"
	mv "$work/classes/org/apache/logging/log4j/core/lookup/JndiLookup.class" "$work/classes/log4shell/JndiLookup.bin"
	printf 'Premain-Class: log4shell.Agent\n' > "$work/manifest"
	jar cfm "$agent" "$work/manifest" -C "$work/classes" log4shell
	chmod 755 /opt/log4shell
	chmod 644 "$agent"
fi

# Single source of truth for JVM flags incompatible with -javaagent (or already loading our agent).
common_excl='-Djava\.system\.class\.loader=|-Xshare:(dump|on)|-XX:\+DumpSharedSpaces|-XX:\+RequireSharedSpaces|-XX:ArchiveClassesAtExit=|-XX:\+AutoCreateSharedArchive|-XX:\+RecordDynamicDumpInfo|-XX:[+-]?AOT|-XX:VMOptionsFile=|-XX:Flags=|-Xoptionsfile=|-javaagent:/opt/log4shell/agent[.]jar([=[:space:]]|$)'
j11_excl="__LOG4SHELL_SKIP_AGENT__([[:space:]]|\$)|--limit-modules([=[:space:]]|\$)|$common_excl"

# The wrapper's scan needs these; without them it would leave the agent out on every start.
for tool in cat tr grep; do [ -x /usr/bin/$tool ]; done
wrapped=0
while IFS= read -r java; do
	[ ! -e "$java.real" ]
	flag=
	for jdk in "$@"; do
		case "$java" in "${jdk%/}"/*)
			flag=' -Dcom.sun.jndi.ldap.object.trustSerialData=false'
			;;
		esac
	done
	is_java8=0
	if grep -qsE '^JAVA_VERSION="?1\.' "${java%/bin/java}/release" "${java%/jre/bin/java}/release"; then
		is_java8=1
	fi
	mv "$java" "$java.real"
	# The agent is omitted when the jar is missing/unreadable or already given, and where the JVM would
	# reject it: a custom system class loader aborts the JVM, --limit-modules can exclude java.instrument
	# on Java 11, and CDS/AOT archive dumps (and caches built without it) fail with any agent. Options are
	# scanned across all positional args (including after -jar/main class), option variables, and on Java 11
	# @argfiles with quotes dropped. Constructs this scan cannot parse the way the JVM does (VM options
	# files, @argfiles in JDK_JAVA_OPTIONS, non-regular/unreadable @argfiles, backslash escapes inside
	# @argfiles, or grep errors) also omit the agent, erring on the side of skipping injection rather than
	# breaking incompatible JVM invocations.
	{
		cat <<-'WRAPPER_HEAD'
			#!/bin/sh
			agent=-javaagent:/opt/log4shell/agent.jar
		WRAPPER_HEAD
		if [ "$is_java8" -eq 1 ]; then
			cat <<-'WRAPPER_J8'
				opts() {
					for arg; do
						printf '%s\n' "$arg"
					done
					printf '%s\n' "$JAVA_TOOL_OPTIONS" "$_JAVA_OPTIONS" "$OPENJ9_JAVA_OPTIONS" "$IBM_JAVA_OPTIONS"
				}
			WRAPPER_J8
			excl="$common_excl"
		else
			cat <<-'WRAPPER_J11'
				opts() {
					for arg; do
						printf '%s\n' "$arg"
						case $arg in
							@@*) ;;
							@*)
								if [ -f "${arg#@}" ] && [ -r "${arg#@}" ]; then
									/usr/bin/grep -q '\\' < "${arg#@}" 2>/dev/null
									[ $? -eq 1 ] && /usr/bin/cat < "${arg#@}" && echo || echo __LOG4SHELL_SKIP_AGENT__
								else
									echo __LOG4SHELL_SKIP_AGENT__
								fi
								;;
						esac
					done
					printf '%s\n' "$JAVA_TOOL_OPTIONS" "$JDK_JAVA_OPTIONS" "$_JAVA_OPTIONS" "$OPENJ9_JAVA_OPTIONS" "$IBM_JAVA_OPTIONS"
				}
				case $JDK_JAVA_OPTIONS in
					*@*)
						printf '%s\n' "$JDK_JAVA_OPTIONS" 2>/dev/null | /usr/bin/tr -d '\042\047' 2>/dev/null | /usr/bin/grep -qE '(^|[[:space:]])@([^@]|$)' 2>/dev/null
						[ $? -eq 1 ] || agent=
						;;
				esac
			WRAPPER_J11
			excl="$j11_excl"
		fi
		printf '%s\n' '[ -f /opt/log4shell/agent.jar ] && [ -r /opt/log4shell/agent.jar ] || agent='
		printf '%s(%s)%s\n' \
			"opts \"\$@\" 2>/dev/null | /usr/bin/tr -d '\042\047' 2>/dev/null | /usr/bin/grep -qE '(^|[[:space:]])" \
			"$excl" \
			"' 2>/dev/null"
		printf '%s\n' '[ $? -eq 1 ] || agent='
		printf 'exec "%s"%s ${agent:+"$agent"} "$@"\n' "$java.real" "$flag"
	} > "$java"
	chmod 755 "$java"
	wrapped=$((wrapped + 1))
done < <(find /opt -path '*/bin/java' -type f | sort)
[ "$wrapped" -gt 0 ]
for jdk in "$@"; do
	found_legacy=0
	while IFS= read -r j; do
		grep -q trustSerialData "$j"
		found_legacy=$((found_legacy + 1))
	done < <(find "${jdk%/}" -path '*/bin/java' -type f)
	[ "$found_legacy" -gt 0 ]
done

bash "$src/verify.sh" "$@"
