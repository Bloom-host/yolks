#!/bin/bash
# Build-time regression suite for the Log4Shell mitigation (run inside a read-only BuildKit bind mount
# via patch.sh, with all scratch files removed on exit so zero test bytes enter any image layer). Runs
# all checks as the non-root container user with zero network dependencies so every amd64 and arm64
# build fails fast on any regression:
#   - Byte-identical java -version parity vs java.real on every wrapped launcher
#   - JndiLookup neutralization on both app and isolated parent-null URLClassLoader classloaders
#   - Agent.transform() stub.clone() immutability and log4shell.agent.active=true health marker
#   - Loopback LDAP javaSerializedData deserialization check (vulnerable on legacy java.real, blocked
#     on wrapped legacy even when agent is bypassed, blocked by default without CLI flag on modern JDKs)
#   - Wrapper edge cases: spaces/globs/backslashes, restricted PATH, duplicate -javaagent, custom
#     system class loader, Java 8 @-arg retention, Java 11 @argfile / @@literal / @fifo /
#     JDK_JAVA_OPTIONS / --limit-modules boot-layer isolation, and HotSpot CDS
set -euo pipefail

src=/tmp/log4shell
work=$(mktemp -d /tmp/log4shell-verify.XXXXXX)
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/src/org/apache/logging/log4j/core/lookup" "$work/classes" "$work/tmp"

cat > "$work/src/org/apache/logging/log4j/core/lookup/JndiLookup.java" <<'EOF'
package org.apache.logging.log4j.core.lookup;
import org.apache.logging.log4j.core.LogEvent;
public class JndiLookup implements StrLookup {
	private final String marker = "VULNERABLE";
	public String lookup(String key) { return marker; }
	public String lookup(LogEvent event, String key) { return marker; }
}
interface StrLookup {}
EOF

cat > "$work/src/DummyLoader.java" <<'EOF'
public class DummyLoader extends ClassLoader {
	public DummyLoader(ClassLoader parent) { super(parent); }
}
EOF

cat > "$work/src/Verify.java" <<'EOF'
import java.io.*;
import java.lang.instrument.*;
import java.lang.management.ManagementFactory;
import java.net.*;
import java.util.*;
import javax.naming.*;
import org.apache.logging.log4j.core.LogEvent;
import org.apache.logging.log4j.core.lookup.JndiLookup;

public class Verify {
	public static volatile boolean deserialized = false;

	public static class Probe implements Serializable {
		private static final long serialVersionUID = 1L;
		private void readObject(ObjectInputStream in) throws IOException, ClassNotFoundException {
			in.defaultReadObject();
			deserialized = true;
		}
	}

	static void fail(String msg) {
		System.err.println("VERIFY FAIL: " + msg);
		System.exit(1);
	}

	static void checkStub(boolean expectVuln) throws Exception {
		JndiLookup j = new JndiLookup();
		String r1 = j.lookup("ldap://127.0.0.1/a");
		String r2 = j.lookup((LogEvent) null, "ldap://127.0.0.1/a");
		if (expectVuln) {
			if (!"VULNERABLE".equals(r1) || !"VULNERABLE".equals(r2)) fail("expected vulnerable JndiLookup");
			if (System.getProperty("log4shell.agent.active") != null) fail("active marker set on java.real");
			return;
		}
		if (!"true".equals(System.getProperty("log4shell.agent.active"))) fail("missing log4shell.agent.active=true");
		if (JndiLookup.class.getDeclaredFields().length != 0 || r1 != null || r2 != null) {
			fail("JndiLookup not neutralized: fields=" + JndiLookup.class.getDeclaredFields().length + " r1=" + r1 + " r2=" + r2);
		}
		// Verify neutralization inside an isolated parent-null URLClassLoader (Forge/ModLauncher/Paperclip).
		URL dirUrl = Verify.class.getProtectionDomain().getCodeSource().getLocation();
		try (URLClassLoader iso = new URLClassLoader(new URL[]{dirUrl}, null)) {
			Class<?> cls = iso.loadClass("org.apache.logging.log4j.core.lookup.JndiLookup");
			if (cls.getDeclaredFields().length != 0) fail("isolated classloader JndiLookup had fields");
			Object inst = cls.getDeclaredConstructor().newInstance();
			Object res = cls.getMethod("lookup", String.class).invoke(inst, "ldap://127.0.0.1/a");
			if (res != null) fail("isolated classloader JndiLookup returned " + res);
		}
	}

	static void checkClone() throws Exception {
		final List<ClassFileTransformer> added = new ArrayList<>();
		Instrumentation fakeInst = (Instrumentation) java.lang.reflect.Proxy.newProxyInstance(
			Instrumentation.class.getClassLoader(),
			new Class<?>[]{Instrumentation.class},
			(p, m, a) -> {
				if ("addTransformer".equals(m.getName())) added.add((ClassFileTransformer) a[0]);
				return null;
			}
		);
		Class<?> agentCls = Class.forName("log4shell.Agent");
		agentCls.getMethod("premain", String.class, Instrumentation.class).invoke(null, "", fakeInst);
		if (added.size() != 1) fail("expected 1 transformer, got " + added.size());
		ClassFileTransformer t = added.get(0);
		byte[] b1 = t.transform(null, "org/apache/logging/log4j/core/lookup/JndiLookup", null, null, new byte[]{1});
		byte[] b2 = t.transform(null, "org/apache/logging/log4j/core/lookup/JndiLookup", null, null, new byte[]{1});
		if (b1 == null || b2 == null || b1 == b2) fail("transform did not return cloned byte[]");
		byte orig = b1[0];
		b1[0] = (byte) (orig ^ 0xFF);
		byte[] b3 = t.transform(null, "org/apache/logging/log4j/core/lookup/JndiLookup", null, null, new byte[]{1});
		if (b3[0] != orig) fail("mutating returned byte[] mutated cached stub");
		if (t.transform(null, "java/lang/String", null, null, new byte[]{1}) != null) fail("transformed unrelated class");
	}

	static byte[] berLen(int len) {
		if (len < 0x80) return new byte[]{(byte) len};
		if (len < 0x100) return new byte[]{(byte) 0x81, (byte) len};
		return new byte[]{(byte) 0x82, (byte) (len >> 8), (byte) (len & 0xff)};
	}
	static byte[] tlv(int tag, byte[]... parts) throws IOException {
		ByteArrayOutputStream body = new ByteArrayOutputStream();
		for (byte[] p : parts) body.write(p);
		byte[] b = body.toByteArray();
		ByteArrayOutputStream out = new ByteArrayOutputStream();
		out.write(tag);
		out.write(berLen(b.length));
		out.write(b);
		return out.toByteArray();
	}
	static byte[] attr(String name, byte[] val) throws IOException {
		return tlv(0x30, tlv(0x04, name.getBytes("UTF-8")), tlv(0x31, tlv(0x04, val)));
	}
	static byte[] readBer(InputStream in) throws IOException {
		int tag = in.read();
		if (tag < 0) return null;
		int b = in.read();
		int len = (b & 0x80) == 0 ? b : 0;
		if ((b & 0x80) != 0) for (int i = 0, n = b & 0x7f; i < n; i++) len = (len << 8) | (in.read() & 0xff);
		byte[] d = new byte[len];
		for (int off = 0, r; off < len; off += r) if ((r = in.read(d, off, len - off)) < 0) throw new EOFException();
		return d;
	}

	static void checkLdapSerial(boolean expectDeser, String expectProp) throws Exception {
		String prop = System.getProperty("com.sun.jndi.ldap.object.trustSerialData");
		if ("false".equals(expectProp) ? !"false".equals(prop) : prop != null) {
			fail("unexpected trustSerialData property: " + prop + " (expected " + expectProp + ")");
		}
		ByteArrayOutputStream baos = new ByteArrayOutputStream();
		try (ObjectOutputStream oos = new ObjectOutputStream(baos)) { oos.writeObject(new Probe()); }
		final byte[] ser = baos.toByteArray();
		deserialized = false;
		final boolean[] served = {false};
		final ServerSocket ss = new ServerSocket(0, 5, InetAddress.getByName("127.0.0.1"));
		Thread t = new Thread(() -> {
			try (Socket s = ss.accept()) {
				s.setSoTimeout(15000);
				InputStream in = s.getInputStream();
				OutputStream out = s.getOutputStream();
				for (byte[] msg; (msg = readBer(in)) != null; ) {
					int idLen = msg[1] & 0xff, msgId = msg[2] & 0xff, op = msg[2 + idLen] & 0xff;
					byte[] id = tlv(0x02, new byte[]{(byte) msgId});
					if (op == 0x60) {
						out.write(tlv(0x30, id, tlv(0x61, tlv(0x0a, new byte[]{0}), tlv(0x04), tlv(0x04))));
					} else if (op == 0x63) {
						byte[] attrs = tlv(0x30,
							attr("objectClass", "javaSerializedObject".getBytes("UTF-8")),
							attr("javaClassName", Probe.class.getName().getBytes("UTF-8")),
							attr("javaSerializedData", ser));
						out.write(tlv(0x30, id, tlv(0x64, tlv(0x04, "cn=a".getBytes("UTF-8")), attrs)));
						out.write(tlv(0x30, id, tlv(0x65, tlv(0x0a, new byte[]{0}), tlv(0x04), tlv(0x04))));
						served[0] = true;
					} else if (op == 0x42) break;
					out.flush();
				}
			} catch (Exception ignored) {}
		});
		t.setDaemon(true);
		t.start();
		try {
			new InitialContext().lookup("ldap://127.0.0.1:" + ss.getLocalPort() + "/cn=a");
		} catch (NamingException ignored) {
		} finally {
			ss.close();
		}
		t.join(5000);
		if (!served[0]) fail("LDAP test server never served SearchResultEntry");
		if (deserialized != expectDeser) {
			fail("LDAP javaSerializedData deserialized=" + deserialized + " (expected " + expectDeser + ")");
		}
	}

	static void checkAgentState(int expectedCount, boolean expectActive) {
		List<String> vmArgs = ManagementFactory.getRuntimeMXBean().getInputArguments();
		long count = vmArgs.stream().filter(a -> a.startsWith("-javaagent:/opt/log4shell/agent.jar")).count();
		if (count != expectedCount) fail("expected agentCount=" + expectedCount + ", got " + count + " in " + vmArgs);
		boolean active = "true".equals(System.getProperty("log4shell.agent.active"));
		if (active != expectActive) fail("expected active=" + expectActive + ", got " + active);
	}

	public static void main(String[] args) throws Exception {
		switch (args[0]) {
			case "vuln":
				checkStub(true);
				if ("legacy".equals(args[1])) checkLdapSerial(true, "unset");
				else checkLdapSerial(false, "unset");
				break;
			case "patched":
				checkStub(false);
				checkLdapSerial(false, args[1]);
				break;
			case "clone":
				checkClone();
				break;
			case "agent":
				checkAgentState(Integer.parseInt(args[1]), Boolean.parseBoolean(args[2]));
				break;
			case "agent-args": {
				checkAgentState(Integer.parseInt(args[1]), Boolean.parseBoolean(args[2]));
				String expected;
				switch (args[3]) {
					case "spaces": expected = "hello world|*.jar|a\\b"; break;
					case "at": expected = "@nonexistent"; break;
					case "double-at": expected = "@@literal"; break;
					default: fail("unknown expected preset: " + args[3]); return;
				}
				String joined = String.join("|", Arrays.copyOfRange(args, 4, args.length));
				if (!expected.equals(joined)) fail("args mangled: expected=" + expected + " got=" + joined);
				break;
			}
			case "bypass-tsd":
				checkAgentState(0, false);
				checkLdapSerial(false, "false");
				break;
			default:
				fail("unknown mode: " + args[0]);
		}
	}
}
EOF

javac -source 8 -target 8 -Xlint:-options -d "$work/classes" "$src/LogEvent.java" \
	"$work/src/org/apache/logging/log4j/core/lookup/JndiLookup.java" \
	"$work/src/DummyLoader.java" \
	"$work/src/Verify.java"

# Java 11+ strict module-layer helper (compiled only when javac supports java.lang.ModuleLayer)
if ! grep -qsE '^JAVA_VERSION="?1\.' "$(dirname "$(readlink -f "$(command -v javac)")")/../release"; then
	cat > "$work/src/CheckModules.java" <<'EOF'
import java.util.stream.Collectors;
public class CheckModules {
	public static void main(String[] args) {
		String mods = ModuleLayer.boot().modules().stream().map(Module::getName).sorted().collect(Collectors.joining(","));
		if (!"java.base".equals(mods)) {
			System.err.println("VERIFY FAIL: expected boot modules=java.base, got " + mods);
			System.exit(1);
		}
	}
}
EOF
	javac -d "$work/classes" "$work/src/CheckModules.java"
fi

chmod 755 "$work"
chmod -R a+rX "$work"
chmod 777 "$work/tmp"

# Shared argfiles and FIFO for Java 11 wrapper checks
printf -- '-Xmx128m' > "$work/tmp/clean.args"
printf '%s\n' '-Dfoo=a\b' > "$work/tmp/backslash.args"
printf -- '-Djava.system.class.loader=DummyLoader' > "$work/tmp/scl.args"
mkfifo "$work/tmp/test.fifo"
chmod 644 "$work/tmp/"*.args "$work/tmp/test.fifo"

# Verify agent.jar stub.clone() immutability once as container
runuser -u container -- java -cp "$work/classes:/opt/log4shell/agent.jar" Verify clone

while IFS= read -r java; do
	is_legacy=0
	expect_tsd=unset
	for jdk in "$@"; do
		case "$java" in "${jdk%/}"/*)
			is_legacy=1
			expect_tsd=false
			;;
		esac
	done
	is_java8=0
	if grep -qsE '^JAVA_VERSION="?1\.' "${java%/bin/java}/release" "${java%/jre/bin/java}/release"; then
		is_java8=1
	fi
	is_openj9=0
	if grep -qsE '^JVM_VARIANT="?Openj9' "${java%/bin/java}/release" "${java%/jre/bin/java}/release"; then
		is_openj9=1
	fi

	# 1. Byte-identical -version output as container
	runuser -u container -- "$java.real" -version </dev/null > "$work/tmp/v.real" 2>&1
	runuser -u container -- "$java" -version </dev/null > "$work/tmp/v.wrap" 2>&1
	cmp -s "$work/tmp/v.real" "$work/tmp/v.wrap"
	rm -f "$work/tmp/v.real" "$work/tmp/v.wrap"

	# 2. Positive control (java.real) + neutralized JndiLookup & LDAP trustSerialData (wrapped java)
	runuser -u container -- "$java.real" -cp "$work/classes" Verify vuln "$([ "$is_legacy" -eq 1 ] && echo legacy || echo modern)" </dev/null
	runuser -u container -- "$java" -cp "$work/classes" Verify patched "$expect_tsd" </dev/null

	# 3. Legacy JDK still blocks LDAP deserialization even when the agent is bypassed
	if [ "$is_legacy" -eq 1 ]; then
		runuser -u container -- "$java" -Djava.system.class.loader=DummyLoader -cp "$work/classes" Verify bypass-tsd </dev/null
	fi

	# 4. Wrapper edge cases: spaces/globs/backslashes, restricted PATH, duplicate agent, custom SCL
	runuser -u container -- "$java" '-Dregex=foo\.bar' -cp "$work/classes" Verify agent-args 1 true spaces 'hello world' '*.jar' 'a\b' </dev/null
	runuser -u container -- env PATH=/nonexistent "$java" -cp "$work/classes" Verify agent 1 true </dev/null
	runuser -u container -- "$java" -javaagent:/opt/log4shell/agent.jar -cp "$work/classes" Verify agent 1 true </dev/null
	runuser -u container -- "$java" -Djava.system.class.loader=DummyLoader -cp "$work/classes" Verify agent 0 false </dev/null

	# 5. Java 8 vs Java 11 specific wrapper rules (asserting literal argument retention)
	if [ "$is_java8" -eq 1 ]; then
		runuser -u container -- "$java" -cp "$work/classes" Verify agent-args 1 true at @nonexistent </dev/null
	else
		runuser -u container -- "$java" "@$work/tmp/clean.args" -cp "$work/classes" Verify agent 1 true </dev/null
		runuser -u container -- "$java" "@$work/tmp/backslash.args" -cp "$work/classes" Verify agent 0 false </dev/null
		runuser -u container -- "$java" "@$work/tmp/scl.args" -cp "$work/classes" Verify agent 0 false </dev/null
		timeout 60 runuser -u container -- "$java" -cp "$work/classes" Verify agent 0 false "@$work/tmp/test.fifo" </dev/null
		runuser -u container -- "$java" -cp "$work/classes" Verify agent-args 1 true double-at @@literal </dev/null
		runuser -u container -- env 'JDK_JAVA_OPTIONS=-Dcontact=ops@example.com' "$java" -cp "$work/classes" Verify agent 1 true </dev/null
		runuser -u container -- env "JDK_JAVA_OPTIONS=@$work/tmp/clean.args" "$java" -cp "$work/classes" Verify agent 0 false </dev/null
		runuser -u container -- "$java" --limit-modules java.base -cp "$work/classes" CheckModules </dev/null
		runuser -u container -- "$java" --limit-modules=java.base -cp "$work/classes" CheckModules </dev/null
	fi

	# 6. HotSpot CDS fail-open (-Xshare:dump, -Xshare:on, -XX:+RequireSharedSpaces)
	if [ "$is_openj9" -eq 0 ]; then
		jsa="$work/tmp/test.jsa"
		rm -f "$jsa"
		if [ "$is_java8" -eq 1 ]; then
			runuser -u container -- "$java" -Xshare:dump -XX:+UnlockDiagnosticVMOptions "-XX:SharedArchiveFile=$jsa" </dev/null >/dev/null 2>&1
			runuser -u container -- "$java" -Xshare:on -XX:+UnlockDiagnosticVMOptions "-XX:SharedArchiveFile=$jsa" -cp "$work/classes" Verify agent 0 false </dev/null
			runuser -u container -- "$java" -XX:+RequireSharedSpaces -XX:+UnlockDiagnosticVMOptions "-XX:SharedArchiveFile=$jsa" -cp "$work/classes" Verify agent 0 false </dev/null
		else
			runuser -u container -- "$java" -Xshare:dump "-XX:SharedArchiveFile=$jsa" </dev/null >/dev/null 2>&1
			runuser -u container -- "$java" -Xshare:on "-XX:SharedArchiveFile=$jsa" -cp "$work/classes" Verify agent 0 false </dev/null
			runuser -u container -- "$java" -XX:+RequireSharedSpaces "-XX:SharedArchiveFile=$jsa" -cp "$work/classes" Verify agent 0 false </dev/null
		fi
		rm -f "$jsa"
	fi
done < <(find /opt -path '*/bin/java' -type f | sort)
