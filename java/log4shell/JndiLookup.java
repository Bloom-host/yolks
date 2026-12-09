package org.apache.logging.log4j.core.lookup;

import org.apache.logging.log4j.core.LogEvent;

/**
 * What Agent hands the JVM in place of log4j's JNDI lookup. Resolves nothing, so ${jndi:...} is
 * logged as typed. Replaced rather than deleted: log4j 2.0-beta9 crashes without the class and 2.8.1
 * logs a warning. StrLookup and LogEvent are only here to compile against.
 */
public class JndiLookup implements StrLookup {
	public String lookup(String key) {
		return null;
	}

	public String lookup(LogEvent event, String key) {
		return null;
	}
}

interface StrLookup {
}
