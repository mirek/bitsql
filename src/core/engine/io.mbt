///|
/// Everything the host can tell the engine.
#derive(Debug, Eq)
pub(all) enum Input {
  Connected(Int32) // connection id
  Received(Int32, Bytes) // raw TDS bytes, arbitrary chunking
  Closed(Int32)
  TimerFired(Int32) // lock timeout, query timeout
  SystemFacts(Array[(String, Int64)]) // host-supplied instance facts
  MonitoringStarted(Int32, Int64) // host CPU count and memory KB
  CpuUsed(Int32, Int64) // connection, measured CPU microseconds for one engine turn
  Measured(Int32, Int64) // connection id, process CPU microseconds
  Resume // continue a time-sliced long query
  HttpCompleted(Int32, Int32, @types.HttpResult) // connection, generation, result
}

///|
/// An input plus the host clock: 100 ns ticks since 0001-01-01 UTC (the
/// datetime2 epoch). The core never reads a clock of its own.
#derive(Debug, Eq)
pub(all) struct Event {
  input : Input
  now : Int64
}

///|
/// Everything the engine can ask the host to do.
#derive(Debug, Eq)
pub(all) enum Output {
  Send(Int32, Bytes)
  Close(Int32)
  SetTimer(Int32, Int32) // timer id, milliseconds
  CancelTimer(Int32)
  Yield // host re-sends Resume on its next turn
  Log(String)
  /// The client's next bytes are a TLS handshake carried in PRELOGIN
  /// packets; once it completes, the connection's traffic is TLS. Emitted
  /// before the PRELOGIN response, which still goes out in plaintext.
  StartTls(Int32)
  /// Login-only encryption ends: from here on both directions are
  /// plaintext again (no close_notify). Emitted before the LOGIN7 response.
  EndTls(Int32)
  Sample(Int32) // host supplies a fresh timestamp and CPU sample
  FetchHttp(Int32, Int32, @types.HttpRequest)
  CancelHttp(Int32, Int32)
}

///|
/// Unix epoch (1970-01-01) in 100 ns ticks since 0001-01-01.
pub const UNIX_EPOCH_TICKS : Int64 = 621355968000000000L

///|
#derive(Debug)
pub(all) struct Config {
  server_name : String
  /// Reported in PRELOGIN and LOGINACK. Default matches the oracle image
  /// (SQL Server 2025, 17.0.5005; see harness skill).
  version : (Int32, Int32, Int32)
  default_database : String
  /// Databases created at startup (host `--database NAME`).
  databases : Array[String]
  /// Create a database on first login instead of failing with 4060
  /// (host `--auto-create-databases`). Off by default: faithful.
  auto_create_databases : Bool
  /// Work units a request may use before failing with 50108 (host
  /// `--max-request-work`).
  max_request_work : Int64
  /// The host can run TLS (PRELOGIN encryption OFF/ON/REQ are honored).
  /// Without it, ON/REQ clients are closed and OFF is answered NOT_SUP.
  tls : Bool
}

///|
pub fn Config::default() -> Config {
  {
    server_name: "bitsql",
    version: (17, 0, 5005),
    default_database: "master",
    databases: [],
    auto_create_databases: false,
    max_request_work: default_max_request_work,
    tls: true,
  }
}

///|
/// Default work budget per request (see `Runtime::charge` in core/exec).
pub let default_max_request_work : Int64 = 300_000_000L
