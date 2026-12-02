import os

public enum HearsayCore {
    public static let version = "0.2.1"
    public static let subsystem = "com.tannervass.hearsay"

    static func logger(_ category: String) -> Logger {
        Logger(subsystem: subsystem, category: category)
    }
}
