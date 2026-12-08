#!/bin/bash
# Build-time patch for JDKs that will never be updated: the pre-8u321/11.0.14 JDK in /opt/java/legacy
# (see java/8/Dockerfile) and 16.0.2. Fails the build unless a java launcher was wrapped.
set -euo pipefail

# CVE-2021-44228 (Log4Shell): these JDKs deserialize any Java object an LDAP server returns to a JNDI
# lookup, so a log4j lookup is still RCE when a gadget is on the classpath. The switch that stops it is
# only read as a system property (java.security and net.properties are ignored), so wrap the launcher
# to pass it. JAVA_TOOL_OPTIONS or the startup command would show in the console.
wrapped=0
for java in $(find "$1" -path '*/bin/java' -type f); do
	mv "$java" "$java.real"
	printf '#!/bin/sh\nexec %s.real -Dcom.sun.jndi.ldap.object.trustSerialData=false "$@"\n' "$java" > "$java"
	chmod 755 "$java"
	wrapped=$((wrapped + 1))
done
[ "$wrapped" -gt 0 ]
