import os

/// App-wide loggers. Use these instead of `print`: `print` goes to the device
/// log in plain text on release builds, readable by anyone with a sysdiagnose.
///
/// Rule: anything that identifies the user's finances (tickers, ISINs,
/// quantities, prices, balances, institution names, OCR text, server response
/// bodies, tokens) is interpolated with `privacy: .private`, which shows in
/// Xcode while debugging and is redacted as `<private>` everywhere else.
/// Counts, status codes and state messages can stay public.
enum Log {
    private static let subsystem = "com.blackforestapps.assetsRack"

    static let app     = Logger(subsystem: subsystem, category: "app")
    static let ticker  = Logger(subsystem: subsystem, category: "ticker")
    static let scanner = Logger(subsystem: subsystem, category: "scanner")
    static let config  = Logger(subsystem: subsystem, category: "config")
}
