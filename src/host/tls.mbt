///|
/// TLS for TDS 7.x (MS-TDS 2.2.6.5 / 3.3.4): after a PRELOGIN exchange that
/// negotiated encryption, the client sends its TLS handshake records inside
/// PRELOGIN packets and expects one PRELOGIN message back per flight. Once
/// the handshake completes, TLS records travel bare on the socket. With
/// login-only encryption (ENCRYPT_OFF) TLS ends right after LOGIN7.
///
/// The engine never sees ciphertext: it asks for TLS with `StartTls` and
/// `EndTls`, and the host feeds it the plaintext.

///|
/// Server key and certificate files, written once at startup.
priv struct TlsFiles {
  key : String
  cert : String
}

///|
/// OpenSSL config capping the protocol at TLS 1.2. SQL Server does TLS 1.3
/// only with TDS 8 (strict). Under TDS 7 wrapping it would also break
/// clients: TLS 1.3 session tickets follow the client's Finished, after the
/// client has already stopped unwrapping PRELOGIN packets. tedious caps at
/// 1.2 itself; tiberius (Prisma's schema engine) does not.
let openssl_conf : String =
  #|openssl_conf = bitsql_init
  #|[bitsql_init]
  #|ssl_conf = bitsql_ssl
  #|[bitsql_ssl]
  #|system_default = bitsql_tls
  #|[bitsql_tls]
  #|MaxProtocol = TLSv1.2
  #|

///|
/// Prepares TLS: writes the built-in certificate (unless `--tls-cert` and
/// `--tls-key` name files), points OpenSSL at the 1.2 cap, then runs a
/// loopback handshake so a missing libssl or a bad key disables TLS at
/// startup with a message instead of failing every encrypted login.
/// The self-test client trusts the built-in certificate (self-signed CA,
/// valid to 2046) directly: `NoVerification` would build the shared client
/// context, which parses the whole system CA store (~26 ms per process start;
/// the harness starts one process per corpus case). A `--tls-cert` may chain
/// to a CA the server does not have, so it keeps `NoVerification`.
async fn setup_tls(args : Array[String]) -> TlsFiles? {
  if args.contains("--no-tls") {
    return None
  }
  try {
    let dir = tls_dir()
    @env.set_env_var("OPENSSL_CONF", dir + "/openssl.cnf")
    let (files, trust) : (TlsFiles, @tls.TrustedRoot) = match
      (flag(args, "--tls-cert"), flag(args, "--tls-key")) {
      (Some(cert), Some(key)) => ({ key, cert, }, NoVerification)
      (None, None) =>
        (
          { key: dir + "/key.pem", cert: dir + "/cert.pem", },
          CustomPemFile(dir + "/cert.pem"),
        )
      _ => fail("--tls-cert and --tls-key go together")
    }
    @async.with_timeout(5000, () => self_test(files, trust))
    Some(files)
  } catch {
    e => {
      @stdio.stderr.write(
        "TLS disabled (encrypting clients will be refused): \{e}\n",
      )
      None
    }
  }
}

///|
/// The OpenSSL config and built-in key/certificate live on disk for the
/// whole process (each accepted connection loads them). A fresh directory
/// per start leaked one directory per server run (the harness starts
/// thousands, which exhausted /tmp's inodes), so the directory is shared:
/// content-addressed under `$TMPDIR` (default /tmp) and per user, built in a
/// staging directory and renamed into place so concurrent starts never see
/// partial files. Repeated starts reuse it; nothing accumulates.
async fn tls_dir() -> String {
  let base = match @env.get_env_var("TMPDIR") {
    Some(dir) if dir != "" => dir
    _ => "/tmp"
  }
  let user = @env.get_env_var("USER").unwrap_or("user")
  let hash = fnv1a(
    openssl_conf + @tlscert.builtin_private_key + @tlscert.builtin_certificate,
  )
  let dir = "\{base}/bitsql-tls-\{user}-\{hash}"
  if @fs.exists(dir) {
    return dir
  }
  let suffix = match @env.rand(8) {
    Some(bytes) =>
      bytes.iter().map(b => b.to_int().to_string(radix=16)).join("")
    None => @env.now().to_string()
  }
  let staging = "\{dir}.staging-\{suffix}"
  @fs.mkdir(staging, permission=0o700)
  errdefer (@fs.rmdir(staging, recursive=true) catch { _ => () })
  @fs.write_file(
    staging + "/openssl.cnf",
    openssl_conf,
    create_mode=CreateOrTruncate,
  )
  @fs.write_file(
    staging + "/key.pem",
    @tlscert.builtin_private_key,
    create_mode=CreateOrTruncate,
    permission=0o600,
  )
  @fs.write_file(
    staging + "/cert.pem",
    @tlscert.builtin_certificate,
    create_mode=CreateOrTruncate,
  )
  // loses the race harmlessly when another start renamed first
  @fs.rename(staging, dir) catch {
    _ => ()
  }
  if @fs.exists(staging) {
    @fs.rmdir(staging, recursive=true) catch {
      _ => ()
    }
  }
  dir
}

///|
fn fnv1a(text : String) -> String {
  let mut hash = 0xcbf29ce484222325UL
  for ch in text {
    hash = (hash ^ ch.to_int().to_uint64()) * 0x100000001b3UL
  }
  hash.to_string(radix=16)
}

///|
/// One handshake and one record each way over in-memory pipes.
#warnings("-alert_internal")
async fn self_test(files : TlsFiles, trust : @tls.TrustedRoot) -> Unit {
  let (server_in, client_out) = @io.pipe()
  let (client_in, server_out) = @io.pipe()
  @async.with_task_group(group => {
    group.spawn_bg(() => {
      let tls = @tls.Tls::server_from_pair(
        server_in,
        server_out,
        private_key_file=files.key,
        private_key_type=PEM,
        certificate_file=files.cert,
        certificate_type=PEM,
      )
      defer tls.close()
      tls.write(tls.read_exactly(4))
    })
    let tls = @tls.Tls::client_from_pair(client_in, client_out, trust~)
    defer tls.close()
    tls.write("ping")
    guard tls.read_exactly(4) == b"ping" else { fail("TLS self-test echo") }
  })
}

///|
/// What a connection's socket currently carries.
priv enum Mode {
  Plain
  /// `StartTls` seen; the client's next bytes start the handshake.
  Pending
  /// Handshake running, or TLS up (`tls` set): socket bytes go to `wire`.
  Tls(TlsWire)
}

///|
/// One accepted connection.
priv struct Conn {
  mut mode : Mode
  /// Every byte to the client, plain and TLS, in order (see `Sink`).
  sink : Sink
}

///|
#warnings("-alert_internal")
priv struct TlsWire {
  /// The socket side of one TLS session, handed to OpenSSL as its reader and
  /// writer. The connection's read loop pushes raw socket bytes into `chunks`.
  /// While `wrapped`, incoming bytes are PRELOGIN packets whose payloads are
  /// TLS records, and outgoing records are batched per flight into one
  /// PRELOGIN message (sent when OpenSSL next waits for input, or when the
  /// handshake completes).
  sink : Sink
  chunks : @aqueue.Queue[Bytes]
  reader_buf : @io.ReaderBuffer
  unwrap : @tds.Reassembler
  mut wrapped : Bool
  mut input : Bytes
  mut input_pos : Int32
  flight : @buffer.Buffer
  /// The session once its handshake completed, until released.
  mut tls : @tls.Tls?
  /// EOF reached OpenSSL or `run_tls` finished: no new write starts; the
  /// session is released once `run_tls` is done and no write is in flight.
  mut ended : Bool
  mut finished : Bool
  /// Replies currently inside `Tls::write` (it suspends while flushing).
  mut writers : Int32
  /// Signalled when `writers` drops to 0.
  idle : @async.CondVar
}

///|
#warnings("-alert_internal")
fn TlsWire::new(sink : Sink) -> TlsWire {
  {
    sink,
    chunks: @aqueue.Queue(kind=Unbounded),
    reader_buf: @io.ReaderBuffer::new(),
    unwrap: @tds.Reassembler::new(),
    wrapped: true,
    input: b"",
    input_pos: 0,
    flight: @buffer.Buffer(),
    tls: None,
    ended: false,
    finished: false,
    writers: 0,
    idle: @async.CondVar::Cond(),
  }
}

///|
/// Sends a reply through the TLS session. A reply can be in flight when the
/// client disconnects (a waiter whose lock was released by another session
/// disconnecting at the same time). `Tls::write` resumes into `SSL_write`
/// after a flush suspends, so two things must not happen under it:
/// - `Tls::close` frees the OpenSSL object (use after free, SIGSEGV): the
///   last writer releases the session instead;
/// - EOF reaching OpenSSL turns its transport `Closed`, after which the
///   retried `SSL_write` reports WANT_WRITE forever (the BIO keeps stale
///   retry flags) and spins: `_direct_read` holds EOF back until no write is
///   in flight.
/// Replies after the end are dropped; the peer is gone and the connection's
/// `Closed` is already queued.
async fn TlsWire::send(self : TlsWire, bytes : Bytes) -> Unit {
  guard self.tls is Some(tls) && !self.ended && !self.wrapped else { return }
  self.writers += 1
  defer {
    self.writers -= 1
    if self.writers == 0 {
      self.idle.broadcast()
    }
    self.release_if_idle()
  }
  tls.write(bytes)
}

///|
/// Called when `run_tls` returns (EOF, `EndTls`, or an error).
fn TlsWire::end(self : TlsWire) -> Unit {
  self.ended = true
  self.finished = true
  self.release_if_idle()
}

///|
fn TlsWire::release_if_idle(self : TlsWire) -> Unit {
  if self.finished && self.writers == 0 && self.tls is Some(tls) {
    self.tls = None
    tls.close()
  }
}

///|
fn TlsWire::send_flight(self : TlsWire) -> Unit {
  guard self.flight.length() > 0 else { return }
  let records = self.flight.to_bytes()
  self.flight.reset()
  // captured: SQL Server's handshake replies are PRELOGIN, EOM, packet id 0
  self.sink.send(@tds.frame(Prelogin, records, first_packet_id=0))
}

///|
#warnings("-alert_internal")
impl @io.Reader for TlsWire with fn _get_internal_buffer(self) {
  self.reader_buf
}

///|
#warnings("-alert_internal")
impl @io.Reader for TlsWire with fn _direct_read(self, buf, offset~, max_len~) {
  if self.wrapped {
    self.send_flight()
  }
  while self.input_pos >= self.input.length() {
    let chunk = self.chunks.get() catch {
      _ => {
        // EOF: let in-flight replies finish first (see `TlsWire::send`)
        while self.writers > 0 {
          self.idle.wait()
        }
        self.ended = true
        return 0
      }
    }
    if self.wrapped {
      let payload = @buffer.Buffer()
      for msg in self.unwrap.push(chunk) {
        guard msg.ty is Prelogin else {
          fail("TLS handshake: expected a PRELOGIN packet")
        }
        payload.write_bytesview(msg.payload)
      }
      self.input = payload.to_bytes()
    } else {
      self.input = chunk
    }
    self.input_pos = 0
  }
  let n = @cmp.minimum(max_len, self.input.length() - self.input_pos)
  buf.blit_from_bytes(offset, self.input, self.input_pos, n)
  self.input_pos += n
  n
}

///|
impl @io.Writer for TlsWire with fn write_once(self, buf, offset~, len~) {
  if self.wrapped {
    self.flight.write_bytesview(buf[offset:offset + len])
  } else {
    self.sink.send(buf[offset:offset + len])
  }
  len
}

///|
#warnings("-alert_internal")
/// Runs one TLS session: handshake, then decrypted bytes go to the engine
/// until EOF, `EndTls` (which closes `chunks`), or an error (which drops
/// the connection, as SQL Server does).
async fn run_tls(
  wire : TlsWire,
  files : TlsFiles,
  deliver : async (Bytes) -> Unit,
) -> Unit {
  let tls = @tls.Tls::server_from_pair(
    wire,
    wire,
    private_key_file=files.key,
    private_key_type=PEM,
    certificate_file=files.cert,
    certificate_type=PEM,
  )
  wire.tls = Some(tls)
  defer wire.end()
  wire.send_flight()
  wire.wrapped = false
  while tls.read_some() is Some(bytes) {
    deliver(bytes)
  }
}
