package log4shell;

import java.io.ByteArrayOutputStream;
import java.io.InputStream;
import java.lang.instrument.ClassFileTransformer;
import java.lang.instrument.Instrumentation;
import java.security.ProtectionDomain;

/**
 * Loaded by every java launcher in the image (see patch.sh). Whenever a class loader defines log4j's
 * JndiLookup, the JVM gets the inert one from JndiLookup.java instead, so server files are never
 * changed. Only the exact class name: a relocated copy would need its references renamed too.
 * Prints nothing, even when it fails.
 */
public final class Agent implements ClassFileTransformer {
	private final byte[] stub;

	private Agent(byte[] stub) {
		this.stub = stub;
	}

	public static void premain(String args, Instrumentation inst) {
		try (InputStream in = Agent.class.getResourceAsStream("JndiLookup.bin")) {
			if (in == null) {
				return;
			}
			ByteArrayOutputStream stub = new ByteArrayOutputStream();
			byte[] buf = new byte[4096];
			for (int n; (n = in.read(buf)) != -1; ) {
				stub.write(buf, 0, n);
			}
			if (stub.size() > 0) {
				inst.addTransformer(new Agent(stub.toByteArray()));
				try {
					System.setProperty("log4shell.agent.active", "true");
				} catch (Throwable ignored) {
					// SecurityManager may deny property writes; the transformer is still registered.
				}
			}
		} catch (Throwable ignored) {
			// A failed agent must not stop the server or show up in its console.
		}
	}

	@Override
	public byte[] transform(ClassLoader loader, String name, Class<?> redefined, ProtectionDomain domain, byte[] bytes) {
		return "org/apache/logging/log4j/core/lookup/JndiLookup".equals(name) ? stub.clone() : null;
	}
}
