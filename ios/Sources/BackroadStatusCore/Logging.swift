//
//  Logging.swift
//  BackroadStatusCore
//
//  Shared `os.Logger` instances used across the SDK. Host apps can
//  include this subsystem when exporting diagnostic logs so SDK-side
//  errors (auth, API, submission queue, etc.) show up alongside
//  host-app entries.
//

import Foundation
import OSLog

/// Subsystem used by every `Logger` in the SDK. Stable string so host
/// apps can filter the unified log by it without reaching into the
/// SDK bundle at runtime.
public let BackroadStatusLogSubsystem = "com.backroadstatus.sdk"

public enum BackroadStatusLog {
    public static let auth     = Logger(subsystem: BackroadStatusLogSubsystem, category: "auth")
    public static let tokens   = Logger(subsystem: BackroadStatusLogSubsystem, category: "tokens")
    public static let api      = Logger(subsystem: BackroadStatusLogSubsystem, category: "api")
    public static let queue    = Logger(subsystem: BackroadStatusLogSubsystem, category: "queue")
    public static let composer = Logger(subsystem: BackroadStatusLogSubsystem, category: "composer")
    public static let style    = Logger(subsystem: BackroadStatusLogSubsystem, category: "style")
}
