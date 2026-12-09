#!/bin/bash
# Build-time patch for CVE-2021-44228 (Log4Shell). Builds /opt/log4shell/agent.jar and wraps every java
# launcher under /opt to load it, so log4j's JNDI lookup resolves nothing on any log4j version without
# touching server files (see Agent.java). JAVA_TOOL_OPTIONS or the startup command would show in the
# console. Fails the build unless a launcher was wrapped, including every JDK passed as an argument.
#
# Usage: patch.sh [JDK...]: the JDKs given also get com.sun.jndi.ldap.object.trustSerialData=false.
# The pre-8u321/11.0.14 JDK in /opt/java/legacy and 16.0.2 will never be updated and deserialize any
# Java object an LDAP server returns to a JNDI lookup, which is RCE when a gadget is on the classpath.
# They only read the switch as a system property (java.security and net.properties are ignored).
set -euo pipefail
cd /tmp/log4shell

# Java 8 bytecode so the agent loads on every JDK in these images. JRE-only images (Azul Prime) have no
# javac and copy /opt/log4shell from a JDK build stage instead.
agent=/opt/log4shell/agent.jar
if [ ! -f "$agent" ]; then
	mkdir -p classes /opt/log4shell
	javac -source 8 -target 8 -Xlint:-options -d classes Agent.java JndiLookup.java LogEvent.java
	mv classes/org/apache/logging/log4j/core/lookup/JndiLookup.class classes/log4shell/JndiLookup.bin
	printf 'Premain-Class: log4shell.Agent\n' > manifest
	jar cfm "$agent" manifest -C classes log4shell
fi

# The wrapper's scan needs these; without them it would leave the agent out on every start.
for tool in cat tr grep; do [ -x /usr/bin/$tool ]; done
wrapped=0
for java in $(find /opt -path '*/bin/java' -type f); do
	flag=
	for jdk in "$@"; do
		case "$java" in "$jdk"/*) flag=' -Dcom.sun.jndi.ldap.object.trustSerialData=false' ;; esac
	done
	mv "$java" "$java.real"
	# The agent is left out when the jar is missing or already given, and where the JVM would refuse it out
	# loud: a custom system class loader aborts the JVM, and CDS/AOT archive dumps (and AOT caches built
	# without it) fail with any agent. The options are read as text (argv, @argfiles, option variables)
	# with comment lines and quotes dropped. What it can't read the way the JVM does also leaves it out:
	# VM options files, @files in JDK_JAVA_OPTIONS or that aren't regular files, backslash escapes, and a
	# scan that fails (grep exits 2). A wrong guess only leaves the server unprotected, never unable to start.
	sed "s|__JAVA__|$java.real$flag|" > "$java" <<-'WRAPPER'
		#!/bin/sh
		agent=-javaagent:/opt/log4shell/agent.jar
		opts() {
			for arg; do
				printf '%s\n' "$arg"
				case $arg in @*) [ -f "${arg#@}" ] && /usr/bin/cat < "${arg#@}" && echo || echo UNREADABLE ;; esac
			done
			printf '%s\n' "$JAVA_TOOL_OPTIONS" "$JDK_JAVA_OPTIONS" "$_JAVA_OPTIONS" "$OPENJ9_JAVA_OPTIONS" "$IBM_JAVA_OPTIONS"
		}
		case $JDK_JAVA_OPTIONS in *@*) agent= ;; esac
		[ -f /opt/log4shell/agent.jar ] || agent=
		opts "$@" 2>/dev/null | /usr/bin/grep -v '^[[:space:]]*#' 2>/dev/null | /usr/bin/tr -d '\042\047' 2>/dev/null | /usr/bin/grep -qE '\\|(^|[[:space:]])(UNREADABLE|-Djava\.system\.class\.loader=|-Xshare:(dump|on)|-XX:\+DumpSharedSpaces|-XX:ArchiveClassesAtExit=|-XX:\+AutoCreateSharedArchive|-XX:\+RecordDynamicDumpInfo|-XX:[+-]?AOT|-XX:VMOptionsFile=|-XX:Flags=|-Xoptionsfile=|-javaagent:/opt/log4shell/agent[.]jar([=[:space:]]|$))' 2>/dev/null
		[ $? -eq 1 ] || agent=
		exec __JAVA__ ${agent:+"$agent"} "$@"
	WRAPPER
	chmod 755 "$java"
	# The agent must load without changing anything java -version prints.
	"$java" -version 2>&1 | cmp -s - <("$java.real" -version 2>&1)
	wrapped=$((wrapped + 1))
done
[ "$wrapped" -gt 0 ]
for jdk in "$@"; do grep -q trustSerialData "$jdk/bin/java"; done
