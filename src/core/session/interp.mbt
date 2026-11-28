///|
/// Raised inside TRY: the error was already completed; CATCH takes over.
/// Fields: error, line, procedure (ERROR_PROCEDURE()), and the nesting
/// level below which a TRY may catch it: a compile error is caught only by
/// a TRY of a calling scope (captured: captured/try-binding-error,
/// gaps-procedures #061).
priv suberror Caught {
  Caught(@types.SqlError, Int32, String?, Int32)
}

///|
fn Session::exec_list(self : Session, stmts : Array[@ast.Stmt]) -> Unit raise {
  let root = self.list_depth == 0
  let stmts = if root { batch_statements(stmts) } else { stmts }
  self.list_depth += 1
  defer {
    self.list_depth -= 1
  }
  for i, s in stmts {
    let measured = root &&
      self.server.monitoring &&
      self.frame().proc_name is None &&
      s.span.start >= 0 &&
      s.span.end <= self.text.length() &&
      s.kind is (Select(_) | Insert(_) | Update(_) | Delete(_) | Merge(_))
    if measured && self.statement_sample is Some({ finished: true, .. }) {
      // an earlier statement still waits for its end sample
      self.sample_boundary(stmts[i:].to_owned())
    }
    if measured && self.statement_sample is None {
      self.prepare_sample(s)
      if self.sample_fresh && self.statement_sample is Some(sample) {
        sample.start = self.rt.now
      } else {
        self.sample_boundary(stmts[i:].to_owned())
      }
    }
    let saved = if root && self.may_resume(s) {
      Some(
        (
          self.snapshot_request(),
          self.frames.map(f => (f, f.copy())),
          self.rt.nest_level,
          self.try_depth,
          self.try_base,
        ),
      )
    } else {
      None
    }
    let out_mark = self.out.length()
    let waits_seen = self.waits_seen
    let configuration_reads_seen = self.configuration_reads_seen
    let embeddings_seen = self.embeddings_seen
    let clock_seen = self.rt.clock_seen
    let temp_db_refs = self.temp_db_refs
    self.exec_one(s) catch {
      Park if !self.attn.hit &&
        (self.embedding_pending is Some(_) || self.batch_resuming) => {
        if saved is Some((snap, frames, level, try_depth, try_base)) {
          let prefix = self.out[:@cmp.minimum(out_mark, self.out.length())].to_owned()
          self.restore_request(snap)
          for (frame, saved_frame) in frames {
            frame.restore(saved_frame)
            self.frames.push(frame)
          }
          self.rt.nest_level = level
          self.try_depth = try_depth
          self.try_base = try_base
          self.out.append(prefix)
          self.batch_resume = Some({
            remaining: stmts[i:].to_owned(),
            waits_seen,
            configuration_reads_seen,
            embeddings_seen,
            clock_seen,
            temp_db_refs,
          })
          self.batch_resuming = true
        }
        raise Park
      }
      e => {
        self.statement_sample = None
        raise e
      }
    }
    if measured && self.statement_sample is Some(sample) {
      if self.rt.error != 0 {
        self.statement_sample = None
        continue
      }
      sample.rows = self.rt.rowcount
      sample.finished = true
      if i + 1 == stmts.length() {
        // nothing later in this list can read the statistics: the engine
        // requests the end sample after the request (or between RPC calls)
        self.sample_requested = true
      } else {
        self.sample_boundary(stmts[i + 1:].to_owned())
      }
    }
  }
}

///|
/// Whether a park in root statement `s` can resume the batch at `s`, which
/// needs the request state from before it: after a sample boundary
/// (`batch_resuming`, which `s` cannot change), or at an embedding call. A
/// query cannot create an external model, so it calls none if none exists.
fn Session::may_resume(self : Session, s : @ast.Stmt) -> Bool {
  self.batch_resuming ||
  !(s.kind is Select({ body: Select({ into: None, .. }), .. })) ||
  self.server.dbs.values().any(db => db.has_external_models())
}

///|
/// Executes one statement and applies SQL Server's error disposition.
fn Session::exec_one(self : Session, s : @ast.Stmt) -> Unit raise {
  self.sample_fresh = false
  self.diagnostic_statement += 1L
  let line = s.span.line
  self.stmt_line = line
  // the current line as SQL Server reports it for errors raised before a
  // statement sets its own (OPEN/FETCH of a missing cursor): DECLARE
  // without initializers and blocks do not set it
  let f = self.frame()
  // after a failed statement the next one reports its own line (captured:
  // stmts/cursor-lines, FETCH after a failed OPEN)
  self.prev_line = if f.line_mark < 0 { line } else { f.line_mark }
  match s.kind {
    Declare(vars) if vars.iter().all(v => v.init is None) => ()
    Block(_) => ()
    _ => f.line_mark = line
  }
  self.recompile_temp_refs(s)
  self.rt.stmt_reads = statement_reads(self.slice(s.span))
  self.rt.stmt_dml = match s.kind {
    Insert(_) | Update(_) | Delete(_) | Merge(_) => true
    Select({ body: Select({ into: Some(_), .. }), .. }) => true
    _ => false
  }
  self.rt.null_eliminated = false
  self.rt.clear_caches()
  self.fk_cache.clear()
  self.tx_ended_in_trigger = false
  self.cur_cmd = 253
  self.ddl_cmd = 0
  self.uncatchable = false
  self.error_line = None
  self.error_module = None
  self.throwing = false
  self.stmt_error = 0
  self.rt.next_row()
  self.deferred.clear()
  self.refresh_tx()
  let snap_temp = self.temp
  let snap_tvars = self.tvars
  let snap_tx = self.tx
  let snap_view = match self.tx {
    Some(tx) => Some(tx.views())
    None => None
  }
  // autocommit: every database (three-part names write other databases)
  let snap_dbs = if self.tx is None {
    Some(copy_map(self.server.dbs))
  } else {
    None
  }
  let out_mark = self.out.length()
  self.read_only_write = None
  let failure = try {
    self.check_http_tables()
    self.exec_stmt(s)
    if self.rt.cancel_pending {
      // A scalar assignment can finish without passing through a row
      // consumer. Its completion belongs to the interrupted statement.
      while self.out.length() > out_mark &&
            self.out.last() is Some(StatementDone(..) | InProcDone(..)) {
        ignore(self.out.pop())
      }
      self.rt.check_cancel()
    }
    // a write to a READ_ONLY database: 3906 instead of the statement's own
    // output, ending the batch (captured: settings/alter-database)
    if self.read_only_write is Some(ro) {
      self.read_only_write = None
      self.out.truncate(out_mark)
      self.cur_cmd = 253
      raise @types.sql_error(
        3906,
        "Failed to update database \"\{ro}\" because the database is read-only.",
      )
    }
    // a deferred binder error no later error reported (bound outside
    // bind_query): still an error
    if !self.deferred.is_empty() {
      raise self.deferred.remove(0)
    }
    None
  } catch {
    @types.SqlError(..) as e => Some(e)
    // An error leaving a trigger: the firing statement completes like a
    // caught statement (count 0) when a TRY catches it, and is terminated
    // (3621) when it ends the batch, except after THROW (captured:
    // gaps-triggers #033, #037, #029).
    Caught(_, _, _, _) as c if self.trigger_unwind => {
      self.trigger_unwind = false
      // MERGE too (captured: gaps-triggers #137)
      let rows = (self.cur_cmd >= 195 && self.cur_cmd <= 197) ||
        self.cur_cmd == 279
      if self.cur_cmd != 253 {
        self.done(self.cur_cmd, count=if rows { Some(0L) } else { None })
      }
      raise c
    }
    AbortBatch if self.trigger_unwind => {
      self.trigger_unwind = false
      let dml = (self.cur_cmd >= 195 && self.cur_cmd <= 197) ||
        self.cur_cmd == 279 ||
        self.cur_cmd == 125 ||
        self.cur_cmd == 126
      // no 3621 after the nesting limit 217 (captured: gaps-triggers #076)
      if dml && !self.throwing && self.rt.error != 217 {
        self.out.push(
          Message({
            number: 3621,
            state: 0,
            class: 0,
            message: "The statement has been terminated.",
            procedure: "",
            line,
          }),
        )
      }
      raise AbortBatch
    }
    // ATTENTION cancelled a wait in this statement (attention.mbt): roll the
    // statement back like a failed one, then unwind the request
    Park | @types.Suspend if self.attn.hit && !self.attn.handled => {
      self.temp = snap_temp
      self.tvars = snap_tvars
      // same statement-level rollback as a failed statement (below)
      match (snap_tx, self.tx, snap_view, snap_dbs) {
        (Some(_), Some(tx), Some(v), _) => tx.restore(v)
        (None, None, _, Some(m)) =>
          for k, db in m {
            if self.server.dbs.contains(k) {
              self.server.dbs[k] = db
            }
          }
        _ => ()
      }
      self.server.wake_all(self.server.locks.release_statement(self.rt.spid))
      if self.rt.cancel_null_warning {
        self.emit_null_warning(line)
      }
      self.statement_attention(out_mark, line)
      raise Park
    }
    @types.Suspend => raise Park
    other => raise other
  }
  // statement-duration locks (and all locks in autocommit) end here
  self.server.wake_all(self.server.locks.release_statement(self.rt.spid))
  guard failure is Some(e) else {
    // a successful statement sets @@ERROR to 0, or to 50000 for
    // RAISERROR ... WITH SETERROR (stmt_error); after EXEC it is the
    // module's last @@ERROR (captured: gaps-procedures #101)
    if !(s.kind
      is (If(_, _, _) | While(_, _) | Block(_) | Exec(_) | ExecString(_))) {
      self.rt.error = self.stmt_error
    }
    return
  }
  let stmt_line = line
  let line = match self.error_line {
    Some(l) => l
    None => udf_error_line(e, line)
  }
  self.frame().line_mark = -1
  // under SET ANSI_WARNINGS OFF SQL Server truncates strings silently and,
  // with ARITHABORT OFF, makes overflow and division by zero NULL: not
  // modelled; with ARITHABORT ON those errors stay (captured: 8115 and 8134
  // under OFF, captured-runs/aggregate-warning-boundaries)
  let e = if !self.ansi_warnings() &&
    (
      [2628, 8152].contains(e.number()) ||
      (
        [8115, 8134].contains(e.number()) &&
        !self.session_flags.get("ARITHABORT").unwrap_or(true)
      )
    ) {
    @types.not_supported("\{e.number()} under SET ANSI_WARNINGS OFF")
  } else {
    e
  }
  let owner = self.module_name()
  // a module's own errors decide its return status (EXEC errors belong to
  // the callee; captured: proc/return-status)
  if e.severity() > 10 && !(s.kind is (Exec(_) | ExecString(_))) {
    let f = self.frame()
    if e.severity() > f.worst {
      f.worst = e.severity()
    }
  }
  // statement-level rollback: discard the failed statement's writes
  self.temp = snap_temp
  self.tvars = snap_tvars
  match (snap_tx, self.tx, snap_view) {
    (Some(_), Some(tx), Some(v)) => tx.restore(v)
    (None, None, _) if self.tx_ended_in_trigger =>
      self.tx_ended_in_trigger = false
    (None, None, _) =>
      if snap_dbs is Some(m) {
        // databases created or dropped by the statement stay so
        for k, db in m {
          if self.server.dbs.contains(k) {
            self.server.dbs[k] = db
          }
        }
      }
    _ => ()
  }
  self.rt.error = self.error_override.unwrap_or(e.number())
  self.error_override = None
  self.rt.rowcount = 0
  // XACT_ABORT ON: inside TRY the transaction becomes uncommittable
  // (XACT_STATE() = -1); outside TRY it is rolled back and the batch ends.
  // RAISERROR never honors XACT_ABORT (THROW does)
  let raiserror = self.cur_cmd == 246 && !self.throwing
  // batch-aborting conversion errors roll back (or doom) the transaction
  // even without XACT_ABORT (captured: savepoint errors/catch runs)
  // and so does MERGE's 8672 (captured: gaps-merge #022: ERROR, then the
  // rollback ENVCHANGE)
  let conversion_abort = [241, 245, 295, 8114, 8169, 8672, 3952, 650].contains(
      e.number(),
    ) ||
    is_identity_overflow(e) ||
    (e.number() == 226 && e.state() == 7 && self.cur_cmd == 253)
  let xact_rollback = (
      (self.xact_abort && !raiserror && e.severity() > 10) || conversion_abort
    ) &&
    self.rt.trancount > 0
  if xact_rollback && self.try_depth > 0 {
    self.rt.xact_state = -1
  }
  // compile errors (raised while binding, before the statement runs) are
  // not caught by TRY in the same scope (captured: captured/try-binding-error)
  if (self.cur_cmd == 253 && is_compile_error(e.number())) ||
    e.number() == @types.EMU_WORK_BUDGET {
    self.uncatchable = true
  }
  if self.try_depth > 0 && !self.uncatchable {
    self.pending.clear()
    self.trailing.clear()
  }
  if self.try_depth > 0 &&
    !self.uncatchable &&
    e.severity() > 10 &&
    e.severity() < 20 {
    // caught DDL errors complete with the statement's own CurCmd
    if self.ddl_cmd != 0 {
      self.cur_cmd = self.ddl_cmd
    }
    // Complete the failed statement without the error flag, then unwind
    // to the enclosing CATCH (docs/reference/completions.md). Its warnings
    // are dropped (captured: no 8153 for a caught MIN(CONVERT(…)) failure).
    self.rt.null_eliminated = false
    if self.cur_cmd != 253 {
      let rows = self.cur_cmd == 193 ||
        (self.cur_cmd >= 195 && self.cur_cmd <= 197)
      self.done(
        self.cur_cmd,
        count=if rows { Some(0L) } else { None },
        result_set=self.cur_cmd == 193,
      )
    }
    if e.number() == 1205 {
      self.abort_transaction()
    }
    raise Caught(e, line, owner, max_nest_level + 1)
  }
  // a compile error that the TRY of its own scope cannot catch is caught by
  // a TRY of a calling scope: the module ends and that CATCH runs
  if self.uncatchable &&
    self.try_base > 0 &&
    e.severity() > 10 &&
    e.severity() < 20 &&
    e.number() != @types.EMU_WORK_BUDGET {
    self.pending.clear()
    self.trailing.clear()
    raise Caught(e, line, owner, self.rt.nest_level)
  }
  // A DML statement failing at run time ends with 3621 "The statement has
  // been terminated." unless the error ends the batch (captured:
  // catalog/filtered-unique, output/dml-error-completion). A batch-ending
  // error completes with 253 unless an OUTPUT result set had started.
  // positioned UPDATE/DELETE (WHERE CURRENT OF) complete with 125/126
  // (captured: captured-runs/cursor #037-#048)
  let dml = (self.cur_cmd >= 195 && self.cur_cmd <= 197) ||
    self.cur_cmd == 279 ||
    self.cur_cmd == 125 ||
    self.cur_cmd == 126
  let ends_batch = aborts_batch(
    e,
    self.cur_cmd,
    self.throwing,
    self.xact_abort && !raiserror,
  )
  // IDENTITY_INSERT errors (544, 545, 339) come without 3621 (captured:
  // captured-runs/identity-insert-*)
  // a negative DML TOP (127) ends the batch after 3621, a NULL one (1014)
  // without it (captured: tail/top-invalid-abort)
  if dml &&
    (!ends_batch || e.number() == 127) &&
    self.trailing.is_empty() &&
    ![544, 545, 339].contains(e.number()) {
    ignore(self.terminated(e))
  }
  let mark = @cmp.minimum(out_mark, self.out.length())
  if dml && ends_batch && !self.out[mark:].iter().any(x => x is ResultSet(_)) {
    self.cur_cmd = 253
  }
  self.flush_pending(line)
  // deferred errors keep the statement's line (4413 of a qualified view
  // reports line 13 after the 207 on line 1; tail/views-binding-errors)
  for d in self.deferred {
    self.message(d, if e.number() == 4413 { stmt_line } else { line })
  }
  self.deferred.clear()
  self.message(e, line)
  if e.number() == 596 && e.severity() == 21 {
    ignore(self.out.pop())
    self.message(e, 0)
    self.out.push(FatalDone(self.cur_cmd))
    self.out.push(Disconnect)
    raise AbortBatch
  }
  // a deadlock victim's transaction is rolled back after the error
  // (captured order: ERROR, ENVCHANGE; locking/deadlock-two-tables), and so
  // is the transaction under XACT_ABORT (captured: proc/xact-abort)
  if e.number() == 1205 || (xact_rollback && self.try_depth == 0) {
    self.abort_transaction()
  }
  self.flush_trailing(line)
  // A batch-ending error completes with 253 unless the statement had sent
  // a result set: uncaught THROW, assignments, IF conditions, PRINT,
  // transaction statements under XACT_ABORT (captured: 
  // captured/nocount-completions, datestrings/implicit#009, savepoint abort run)
  let result_started = self.out[mark:].iter().any(x => x is ResultSet(_))
  let cmd = if self.throwing || (ends_batch && !result_started) {
    253
  } else {
    self.cur_cmd
  }
  // Inside a module an aborting error sends no completion of its own: a
  // compile-time error ends the module (AbortScope), any other ends the
  // whole batch, whose outermost level completes it (captured:
  // gaps-procedures #057, #060, proc/abort-tokens, gaps-triggers #029).
  if ends_batch && self.rt.nest_level > 0 {
    if scope_abort(
        e,
        self.cur_cmd,
        self.throwing,
        self.xact_abort && !raiserror,
      ) {
      raise AbortScope
    }
    self.abort_cmd = Some(cmd)
    raise AbortBatch
  }
  // an XML parse error in an RPC request has no DONEINPROC: DONEPROC
  // follows the ERROR (captured: xml/rpc#001); so has a JSON error
  // (captured: captured-runs/isjson-depth, json-constructors#087/#091)
  if !(self.rpc &&
    (
      (e.number() >= 9400 && e.number() < 9500) ||
      json_aborts_batch(e) ||
      top_value_error(e)
    )) {
    self.done(cmd, error=true)
  }
  if ends_batch {
    raise AbortBatch
  }
}

///|
/// An aborting error that ends only the current module: a compile-time
/// (cmd 253) error that no other rule makes batch-aborting.
fn scope_abort(
  e : @types.SqlError,
  cmd : Int32,
  throwing : Bool,
  xact_abort : Bool,
) -> Bool {
  cmd == 253 && !aborts_batch(e, 0, throwing, xact_abort)
}

///|
/// Uncaught errors that end the batch rather than just the statement.
fn aborts_batch(
  e : @types.SqlError,
  cmd : Int32,
  throwing : Bool,
  xact_abort : Bool,
) -> Bool {
  let n = e.number()
  throwing ||
  cmd == 253 ||
  (xact_abort && e.severity() > 10) ||
  e.severity() >= 20 ||
  n == 241 ||
  n == 245 ||
  n == 3952 ||
  // READPAST outside READ COMMITTED / REPEATABLE READ (captured:
  // tail5/b2-readpast)
  n == 650 ||
  n == 295 ||
  n == 8114 ||
  // uniqueidentifier conversion (captured: captured-runs/guid-assignment)
  n == 8169 ||
  n == 8672 ||
  n == 529 ||
  // Native vector input overflow aborts following statements (vector-json).
  n == 42241 ||
  (n == 42204 && e.state() == 4) ||
  // USE of a missing database, also inside dynamic SQL (captured: corpus
  // orm/dynamic-use)
  n == 911 ||
  n == 11728 ||
  n == 217 ||
  // *FROMPARTS invalid arguments (captured: an RPC ends without
  // DONEINPROC, captured-runs/temporal-parts #196)
  n == 289 ||
  is_identity_overflow(e) ||
  // XML parse errors (captured: xml/type#059, xml/rpc#001)
  (n >= 9400 && n < 9500) ||
  json_aborts_batch(e) ||
  top_value_error(e) ||
  (n >= 50100 && n <= 50199)
}

///|
/// Invalid TOP / FETCH values at run time (1014 NULL, 127 negative, 1031
/// percent): class 15, they end the batch without a rollback, and in an RPC
/// DONEPROC follows the ERROR (captured: tail/top-invalid, captured-runs
/// select-top-percent#045).
fn top_value_error(e : @types.SqlError) -> Bool {
  e.severity() == 15 && [1014, 127, 1031, 4116].contains(e.number())
}

///|
/// JSON run-time errors (136xx, and the NULL path 8116 state 8 of the JSON
/// functions) end the batch (captured json3 probes: the next statement does
/// not run; a TRY still catches them).
fn json_aborts_batch(e : @types.SqlError) -> Bool {
  let n = e.number()
  n == 5302 ||
  n == 22020 ||
  (n >= 13600 && n < 13700) ||
  (n == 8116 && e.state() == 8)
}

///|
fn Session::exec_block(self : Session, s : @ast.Stmt) -> Unit raise {
  match s.kind {
    Block(list) => self.exec_list(list)
    _ => self.exec_one(s)
  }
}

///|
fn Session::eval(
  self : Session,
  e : @ast.Expr,
) -> (@types.Value, @types.SqlType) raise {
  let b = @bind.bind_expr(self.env(), e)
  (@exec.eval(self.ctx(), b), b.ty)
}

///|
fn Session::assign(
  self : Session,
  name : String,
  op : @ast.AssignOp,
  e : @ast.Expr,
) -> Unit raise {
  let (info, value_expr) = self.bind_assignment(name, op, e)
  let v = @exec.eval(self.ctx(), value_expr)
  self.frame().values[info.slot] = if info.ty is Json &&
    value_expr.kind is Lit(Null) &&
    value_expr.ty is Int {
    Null
  } else {
    @types.assign(v, value_expr.ty, info.ty, dates=self.rt.dates)
  }
}

///|
/// Binds `@name op= e` with its compile-time type check (also used by the
/// batch pre-bind, prebind.mbt).
fn Session::bind_assignment(
  self : Session,
  name : String,
  op : @ast.AssignOp,
  e : @ast.Expr,
) -> (@bind.VarInfo, @ir.Expr) raise {
  let info = match self.frame().vars.get(name.to_lower()) {
    Some(v) => v
    None =>
      raise @types.sql_error(
        137,
        "Must declare the scalar variable \"\{name}\".",
        state=2,
        severity=15,
      )
  }
  let env = self.env()
  let rhs = @bind.bind_expr(env, e)
  let current : @ir.Expr = {
    kind: Var(info.slot),
    ty: info.ty,
    nullable: true,
  }
  let value_expr = @bind.compound_assignment(env, op, current, rhs)
  // compile-time in SQL Server: the error's DONE has CurCmd 253 (captured)
  // (an untyped NULL literal is assignable to anything, xml included)
  let failed = try {
    if !(value_expr.kind is Lit(Null) && value_expr.ty is Int) {
      @types.check_store(value_expr.ty, info.ty)
    }
  } catch {
    e => Some(e)
  } noraise {
    _ => None
  }
  if failed is Some(e) {
    self.cur_cmd = 253
    raise e
  }
  (info, value_expr)
}

///|
fn Session::exec_stmt(self : Session, s : @ast.Stmt) -> Unit raise {
  self.check_cross_database_ddl(s.kind)
  if self.exec_in_table_database(s) {
    return
  }
  match s.kind {
    Select(q) => self.exec_select(q, s.span.line)
    Declare(vars) => {
      // captured (query/select-into-assign): one DONE for the whole
      // DECLARE, however many variables are initialized
      let mut initialized = false
      for v in vars {
        if is_cursor_type(v.type_) {
          // a cursor variable: no cursor until SET assigns one
          self.frame().cursor_vars[v.name.to_lower()] = None
          continue
        }
        let ty = match self.declared_var_type(v.name, v.type_) {
          ScalarDecl(ty, _, _) => ty
          TableDecl(ut) => {
            self.declare_typed_table(v.name, ut)
            continue
          }
        }
        if ty.is_lob() {
          raise @types.lob_variable_error()
        }
        let key = v.name.to_lower()
        let existing = self.frame().vars.contains(key) ||
          self.frame().tables.contains(key)
        // declared at compile time (declare_hoist.mbt): running the
        // DECLARE again keeps the value; only an initializer assigns
        if existing && self.frame().decl_sites.get(key) == Some(v.span.start) {
          if v.init is Some(init) {
            self.cur_cmd = 193
            self.assign(v.name, Assign, init)
            initialized = true
          }
          continue
        }
        if existing {
          raise @types.sql_error(
            134,
            "The variable name '\{v.name}' has already been declared. Variable names must be unique within a query batch or stored procedure.",
            severity=15,
          )
        }
        ignore(self.frame().add_var(v.name, ty))
        self.frame().decl_sites[key] = v.span.start
        if v.init is Some(init) {
          self.cur_cmd = 193
          self.assign(v.name, Assign, init)
          initialized = true
        }
      }
      if initialized {
        self.rt.rowcount = 1
        self.done(193, count=Some(1L))
      }
    }
    SetVarMethod(name, meth, args) => {
      self.cur_cmd = 253
      let (info, bound) = self.bind_var_mutator(name, meth.name, args)
      self.cur_cmd = 193
      let value = @exec.eval(self.ctx(), bound)
      self.frame().values[info.slot] = value
      self.rt.rowcount = 1
      self.done(193, count=Some(1L))
    }
    SetVar(name, _, e) if self.frame().cursor_vars.contains(name.to_lower()) =>
      self.assign_cursor_var(name, e)
    SetVar(name, op, e) => {
      self.cur_cmd = 193
      self.assign(name, op, e)
      self.rt.rowcount = 1
      self.done(193, count=Some(1L))
    }
    SetOption(names, value) => {
      // captured: SET resets @@ROWCOUNT (traps/rowcount-reset)
      self.rt.rowcount = 0
      match self.set_options(names, value, s.span.line) {
        Some(cmd) => self.done(cmd)
        None => self.schema_ddl = true // no DONE (batch-final DONE if alone)
      }
    }
    SetIsolation(level) => {
      self.rt.rowcount = 0
      self.isolation = level.to_upper()
      // captured: CurCmd 249 (corpus set/each)
      self.done(249)
    }
    Print(e) => {
      self.cur_cmd = 247
      let (v, ty) = self.eval(e)
      // up to 8000 bytes (4000 characters of nvarchar); an empty or NULL
      // message prints one space (captured: captured/print-unicode)
      let limit : @types.SqlType = if ty.is_unicode() {
        NVarChar(Some(4000), @types.default_collation)
      } else {
        VarChar(Some(8000), @types.default_collation)
      }
      // captured: PRINT of a sql_variant is 257 (no implicit conversion)
      let text = match @types.assign(v, ty, limit) {
        String(t) if t != "" => t
        _ => " "
      }
      self.info(0, 1, text, s.span.line)
      self.rt.rowcount = 0
      self.done(247)
    }
    RaisError(args, options~) => self.exec_raiserror(args, options, s.span.line)
    Throw(args) => self.exec_throw(args)
    If(cond, then_, else_) => {
      self.lock_expr_reads(cond)
      let b = @bind.bind_expr(self.env(), cond)
      let v = @exec.eval(self.ctx(), b)
      // captured: IF resets @@ROWCOUNT (traps/rowcount-reset)
      self.rt.rowcount = 0
      self.done(192)
      if @exec.is_true(v) {
        self.exec_block(then_)
        match else_ {
          Some(e) => self.declare_skipped_tables(e)
          None => ()
        }
      } else {
        self.declare_skipped_tables(then_)
        if else_ is Some(e) {
          self.exec_block(e)
        }
      }
    }
    While(cond, body) => {
      self.lock_expr_reads(cond)
      let b = @bind.bind_expr(self.env(), cond)
      while true {
        self.rt.charge(10L)
        let v = @exec.eval(self.ctx(), b)
        self.done(192)
        if !@exec.is_true(v) {
          break
        }
        let flow = try {
          self.exec_block(body)
          0
        } catch {
          Break => 1
          Continue => 2
          other => raise other
        }
        if flow == 1 {
          break
        }
      }
      self.declare_skipped_tables(body)
    }
    Block(list) => self.exec_list(list)
    Break => {
      self.done(202)
      raise Break
    }
    Continue => {
      self.done(202)
      raise Continue
    }
    Return(e) => {
      let status = match e {
        Some(x) => {
          let (v, ty) = self.eval(x)
          match @types.cast(v, ty, Int) {
            Int(i) => Some(i)
            _ => {
              // captured: gaps-procedures #025 (INFO before the DONEINPROC)
              let name = self.module_name().unwrap_or("")
              self.info(
                282,
                1,
                "The '\{name}' procedure attempted to return a status of NULL, which is not allowed. A status of 0 will be returned instead.",
                s.span.line,
              )
              Some(0)
            }
          }
        }
        None => None
      }
      // Bare RETURN completes with 219 and resets @@ROWCOUNT; RETURN <expr>
      // completes like an assignment (193, count 1) (captured:
      // smoke/proc-return-output, captured/catch-return-rpc, gaps-procedures
      // #031).
      if status is Some(_) {
        self.rt.rowcount = 1
        self.done(193, count=Some(1L))
      } else {
        self.rt.rowcount = 0
        self.done(219)
      }
      raise Return(status)
    }
    TryCatch(body, handler) => self.exec_try(body, handler)
    Reconfigure(..) => self.reconfigure()
    BeginTran(name~, ..) => {
      self.rt.rowcount = 0 // captured: traps/rowcount-reset
      let name = self.tran_name(name)
      self.begin_tx(name~)
      self.rt.trancount += 1
      self.rt.xact_state = if self.rt.xact_state == -1 { -1 } else { 1 }
      if self.rt.trancount == 1 {
        self.out.push(EnvChange(BeginTransaction(self.tx_descriptor())))
      }
      self.done(212)
    }
    Commit(..) => {
      self.rt.rowcount = 0 // captured: traps/rowcount-reset
      self.cur_cmd = 213
      if self.rt.trancount == 0 {
        raise @types.sql_error(
          3902, "The COMMIT TRANSACTION request has no corresponding BEGIN TRANSACTION.",
        )
      }
      if self.rt.xact_state == -1 {
        raise doomed_error()
      }
      self.rt.trancount -= 1
      if self.rt.trancount == 0 {
        let d = self.tx_descriptor()
        let implicit = self.implicit_tx
        self.commit_tx()
        self.rt.xact_state = 0
        if !implicit {
          self.out.push(EnvChange(CommitTransaction(d)))
        }
      }
      self.done(213)
    }
    Rollback(name~) => {
      self.rt.rowcount = 0 // captured: traps/rowcount-reset
      self.cur_cmd = 210
      if self.rt.trancount == 0 {
        raise @types.sql_error(
          3903, "The ROLLBACK TRANSACTION request has no corresponding BEGIN TRANSACTION.",
        )
      }
      // Savepoints first (innermost, names compared under the collation;
      // rolling back to one also removes it and later ones), then the
      // outermost transaction's name (case-sensitive), else 6401; no name
      // or NULL rolls back everything (captured: captured-runs/savepoint).
      match (self.tran_name(name), self.tx) {
        (Some(n), Some(tx)) =>
          match tx.savepoint_index(n, self.db_collation()) {
            Some(i) => {
              if self.rt.xact_state == -1 {
                raise @types.sql_error(
                  3931, "The current transaction cannot be committed and cannot be rolled back to a savepoint. Roll back the entire transaction.",
                )
              }
              let (_, views, temp) = tx.savepoints[i]
              tx.restore(views)
              self.temp = temp
              tx.savepoints.truncate(i)
              self.done(210)
              return
            }
            None =>
              if tx.name != Some(n) {
                raise @types.sql_error(
                  6401,
                  "Cannot roll back \{n}. No transaction or savepoint of that name was found.",
                  state=if n == "" { 2 } else { 1 },
                )
              }
          }
        _ => ()
      }
      let d = self.tx_descriptor()
      self.rt.trancount = 0
      self.rt.xact_state = 0
      let implicit = self.implicit_tx
      self.rollback_tx()
      if !implicit {
        self.out.push(EnvChange(RollbackTransaction(d)))
      }
      self.done(210)
    }
    Save(name~) => {
      self.rt.rowcount = 0 // captured: traps/rowcount-reset
      self.cur_cmd = 214
      let name = self.tran_name(name)
      if self.rt.trancount == 0 {
        // ends the batch (DONE 253) unless caught; a TRY completes the
        // SAVE with 214 (captured: savepoint none/catch runs)
        self.cur_cmd = 253
        self.ddl_cmd = 214
        raise @types.sql_error(
          628,
          "Cannot issue SAVE TRANSACTION when there is no active transaction.",
          state=0,
        )
      }
      if self.rt.xact_state == -1 {
        raise doomed_error()
      }
      match (name, self.tx) {
        (Some(sp), Some(tx)) => tx.savepoints.push((sp, tx.views(), self.temp))
        _ => ()
      }
      self.done(214)
    }
    CreateTable(ct) => {
      self.ddl_cmd = 198
      if self.names_other_database(ct.name) {
        self.exec_create_table_in(ct)
      } else {
        self.exec_create_table(ct)
      }
    }
    DeclareTable(name, body) =>
      self.exec_declare_table(name, body, s.span.start)
    Drop(kind, if_exists~, names) => self.exec_drop(kind, if_exists, names)
    Insert(ins) => self.exec_insert(ins)
    Update(u) => self.exec_update(u)
    Delete(d) => self.exec_delete(d)
    Merge(m) => self.exec_merge(m)
    CreateDatabase(name, collate~) => self.exec_create_database(name, collate)
    AlterDatabase(target~, action) => self.exec_alter_database(target, action)
    Use(name) => self.exec_use(name)
    Truncate(name) => self.exec_truncate(name)
    SetIdentityInsert(name, on) =>
      match self.find_table(name) {
        Some((_, t)) => {
          // the name as written (captured: 
          // captured-runs/identity-insert-name-errors, 'DbO.PLAIN'); also for OFF
          // (gaps-rowversion_identity #180)
          if t.columns.iter().all(c => c.identity is None) {
            raise @types.sql_error(
              8106,
              "Table '\{object_text(name)}' does not have the identity property. Cannot perform SET operation.",
            )
          }
          if on {
            // captured: another table's ON is 8107 naming it in three
            // parts (gaps-rowversion_identity #166)
            match self.identity_insert {
              Some(other) if other != t.id => {
                let full = match self.db_of(0).table(other) {
                  Some(o) => "\{self.rt.database}.\{o.schema}.\{o.name}"
                  None =>
                    match self.temp.table(other) {
                      Some(o) => "tempdb.\{o.schema}.\{o.name}"
                      None => "?"
                    }
                }
                raise @types.sql_error(
                  8107,
                  "IDENTITY_INSERT is already ON for table '\{full}'. Cannot perform SET operation for table '\{object_text(name)}'.",
                )
              }
              _ => ()
            }
            self.identity_insert = Some(t.id)
          } else if self.identity_insert == Some(t.id) {
            self.identity_insert = None
          }
          // captured: 183 / 184 (corpus set/each)
          self.done(if on { 183 } else { 184 })
        }
        None =>
          raise @types.sql_error(
            1088,
            "Cannot find the object \"\{object_text(name)}\" because it does not exist or you do not have permissions.",
            state=11,
          )
      }
    // catalog DDL (ddl*.mbt)
    CreateProcedure(p) => self.exec_create_procedure(p, s.span.start)
    CreateView(v) => self.exec_create_view(v, s.span.start)
    CreateFunction(f) => self.exec_create_function(f, s.span.start)
    CreateTrigger(t) => self.exec_create_trigger(t, s.span.start)
    CreateSchema(name, ..) => self.exec_create_schema(name)
    AlterSchemaTransfer(schema, cls, name) => {
      // a caught transfer error sends no DONE before CATCH (captured:
      // tail5/b2-schema-transfer)
      self.ddl_cmd = 253
      self.exec_schema_transfer(schema, cls, name)
    }
    CreateType(ct) => self.exec_create_type(ct)
    CreateSynonym(name, base) => self.exec_create_synonym(name, base)
    ExternalModel(mode, name, owner~, options~) =>
      self.exec_external_model(mode, name, owner, options)
    DropExternalModel(name) => self.exec_drop_external_model(name)
    CreateSequence(name, type_~, options~) =>
      self.exec_create_sequence(name, type_, options, s.span.start, s.span.line)
    InsertBulk(name, _, options) => self.exec_insert_bulk(name, options)
    AlterSequence(name, options) =>
      self.exec_alter_sequence(name, options, s.span.line)
    EnableTrigger(enable~, names, table) =>
      self.exec_enable_trigger(enable, names, table)
    AlterTable(name, action) => {
      self.ddl_cmd = 216
      self.exec_alter_table(name, action)
    }
    CreateIndex(ci) => {
      self.ddl_cmd = 200
      self.exec_create_index(ci)
    }
    DropIndex(if_exists~, items) => self.exec_drop_index(if_exists, items)
    AlterIndex(index~, table~, action~, options~) =>
      self.exec_alter_index(index, table, action, options)
    Exec(e) => self.exec_proc_stmt(e, s.span.line)
    ExecString(parts) => self.exec_string(parts)
    DeclareCursor(c) => self.exec_declare_cursor(c)
    SetCursor(c) => self.exec_set_cursor(c)
    OpenCursor(name, global~) => self.exec_open_cursor(name, global)
    Fetch(f) => self.exec_fetch(f)
    CloseCursor(name, global~) => self.exec_close_cursor(name, global)
    Deallocate(name, global~) => self.exec_deallocate(name, global)
    WaitFor(kind, e) => self.exec_waitfor(kind, e)
    Dbcc(name, args, options) =>
      self.exec_dbcc(name, args, options, s.span.line)
    Backup(log~, database~, devices~, options~) =>
      self.exec_backup(log, database, devices, options)
    Restore(kind~, database~, devices~, options~) =>
      self.exec_restore(kind, database, devices, options)
    _ => raise @types.not_supported(stmt_name(s))
  }
}

///|
fn stmt_name(s : @ast.Stmt) -> String {
  let text = s.to_sexp()
  let end = match text.find(" ") {
    Some(i) => i
    None => text.length()
  }
  "statement " + text.unsafe_substring(start=1, end~)
}

///|
fn Session::exec_select(
  self : Session,
  q : @ast.Query,
  line : Int32,
) -> Unit raise {
  // SELECT @v = expr assignments
  if q.body is Select(sel) &&
    sel.items.iter().any(i => i.kind is Assign(_, _, _)) {
    if !sel.items.iter().all(i => i.kind is Assign(_, _, _)) {
      raise @types.sql_error(
        141,
        "A SELECT statement that assigns a value to a variable must not be combined with data-retrieval operations.",
        severity=15,
      )
    }
    if !sel.from.is_empty() ||
      !q.ctes.is_empty() ||
      q.for_clause is Some(_) ||
      sel.where_ is Some(_) ||
      !sel.group_by.is_empty() ||
      sel.having is Some(_) ||
      !q.order_by.is_empty() {
      self.exec_assignment_select(q, line)
      return
    }
    self.cur_cmd = 193
    for item in sel.items {
      guard item.kind is Assign(name, op, e) else { continue }
      self.assign(name, op, e)
    }
    self.rt.rowcount = 1
    self.done(193, count=Some(1L))
    return
  }
  if q.body is Select(sel) && sel.into is Some(into) {
    self.exec_select_into(q, sel, into, line)
    return
  }
  self.exec_query(q, line)
}

///|
fn Session::exec_raiserror(
  self : Session,
  args : Array[@ast.Expr],
  options : Array[String],
  line : Int32,
) -> Unit raise {
  self.cur_cmd = 246
  let values = args.map(a => self.eval(a))
  let (msg_v, _) = values[0]
  let severity = values
    .get(1)
    .map(x => x.0.as_int64().unwrap_or(0L).to_int())
    .unwrap_or(16)
  let state = values
    .get(2)
    .map(x => x.0.as_int64().unwrap_or(0L).to_int())
    .unwrap_or(1)
  let severity = if severity < 0 { 0 } else { severity }
  let state = if state < 0 { 1 } else { state }
  let (number, text) = match msg_v {
    String(fmt) => {
      let types : Array[@types.SqlType?] = []
      for k in 3..<args.length() {
        types.push(if args[k].kind is Null { None } else { Some(values[k].1) })
      }
      // format errors report their own number; @@ERROR becomes 50000
      // (captured: captured/raiserror-failure-counter)
      // format errors report their own number; @@ERROR becomes 50000 when
      // the RAISERROR would have set it (severity > 10 or SETERROR;
      // captured: captured/raiserror-failure-counter)
      if severity > 10 || options.contains("SETERROR") {
        self.error_override = Some(50000)
      }
      let text = format_raiserror(
        fmt,
        values[3:].to_owned().map(x => x.0),
        types~,
      )
      self.error_override = None
      (50000, text)
    }
    other =>
      match other.as_int64() {
        Some(id) if id > 50000L => {
          // no sp_addmessage: every user message id is missing (captured)
          self.error_override = Some(id.to_int())
          raise @types.sql_error(
            18054,
            "Error \{id}, severity \{severity}, state \{state} was raised, but no message with that error number was found in sys.messages. If error is larger than 50000, make sure the user-defined message is added using sp_addmessage.",
          )
        }
        _ => raise @types.not_supported("RAISERROR with a system message id")
      }
  }
  if severity > 18 && !options.contains("LOG") {
    raise @types.sql_error(
      2754, "Error severity levels greater than 18 can only be specified by members of the sysadmin role, using the WITH LOG option.",
    )
  }
  if severity > 18 {
    raise @types.not_supported("RAISERROR WITH LOG severity above 18")
  }
  if options.contains("SETERROR") {
    self.stmt_error = number
  }
  if severity <= 10 {
    // Informational: INFO token whose class is the severity, except 10 is
    // sent as 0 (captured: captured/raiserror 9 → 9, 10 → 0).
    self.out.push(
      Message({
        number,
        state,
        class: if severity == 10 {
          0
        } else {
          severity
        },
        message: text,
        procedure: "",
        line,
      }),
    )
    self.rt.rowcount = 0
    self.done(246)
    return
  }
  raise @types.sql_error(number, text, state~, severity~)
}

///|
fn Session::exec_throw(self : Session, args : Array[@ast.Expr]) -> Unit raise {
  self.cur_cmd = 246
  self.throwing = true
  if args.is_empty() {
    match self.rt.catch_error {
      Some(err) =>
        raise @types.sql_error(
          err.number,
          err.message,
          state=err.state,
          severity=err.severity,
        )
      None =>
        raise @types.sql_error(
          10704,
          "To rethrow an error, a THROW statement must be used inside a CATCH block. Insert the THROW statement inside a CATCH block, or add error handling to the existing THROW statement.",
          severity=15,
        )
    }
  }
  let number = self.eval(args[0]).0.as_int64().unwrap_or(0L).to_int()
  let text = match self.eval(args[1]) {
    (String(t), _) => t
    (v, ty) =>
      match @types.cast(v, ty, NVarChar(Some(2048), @types.default_collation)) {
        String(t) => t
        _ => ""
      }
  }
  let state = self.eval(args[2]).0.as_int64().unwrap_or(1L).to_int()
  if number < 50000 {
    raise @types.sql_error(
      35100,
      "Error number \{number} in the THROW statement is outside the valid range. Specify an error number in the valid range of 50000 to 2147483647.",
    )
  }
  raise @types.sql_error(number, text, state~, severity=16)
}

///|
fn Session::exec_try(
  self : Session,
  body : Array[@ast.Stmt],
  handler : Array[@ast.Stmt],
) -> Unit raise {
  self.done(349)
  self.try_depth += 1
  let caught = try {
    self.exec_list(body)
    None
  } catch {
    Caught(e, line, procedure, below) if self.rt.nest_level < below =>
      Some((e, line, procedure))
    other => {
      self.try_depth -= 1
      raise other
    }
  }
  self.try_depth -= 1
  match caught {
    None => ()
    Some((e, line, procedure)) => {
      self.done(350)
      let saved = self.rt.catch_error
      self.rt.catch_error = Some({
        number: e.number(),
        severity: e.severity(),
        state: e.state(),
        message: e.message(),
        line,
        procedure,
      })
      errdefer {
        self.rt.catch_error = saved
      }
      self.exec_list(handler)
      self.rt.catch_error = saved
    }
  }
  // The construct completes with 351 whether or not CATCH ran (captured:
  // captured/control-completion-tokens #10/#11) and sets @@ROWCOUNT to 0
  // (captured: captured-runs aggregate-warning-boundaries#022,
  // tail/try-catch-rowcount).
  self.rt.rowcount = 0
  self.done(351)
}

///|
/// Binder errors SQL Server reports while compiling (or recompiling) a
/// statement, which TRY in the same scope cannot catch.
fn is_compile_error(n : Int32) -> Bool {
  // 4413 and the FROM exposed-name errors 1011-1013 too (probed:
  // tail/views-binding-errors, tail/views-exposed-names)
  [
    8117, 8116, 206, 402, 207, 4104, 209, 8120, 147, 4108, 4109, 4413, 1011, 1012,
    1013,
  ].contains(n)
}

///|
/// Does a statement that calls XACT_STATE() also read data or metadata (a
/// FROM clause, IDENT_CURRENT, OBJECT_ID)? Token-level, so string literals
/// and comments do not count.
fn statement_reads(text : String) -> Bool {
  if !contains_ascii_upper(text, "XACT_STATE") {
    return false
  }
  let toks = @lex.lex(text) catch { _ => return false }
  for k, t in toks {
    if t.is_kw("FROM") {
      return true
    }
    if (t.is_kw("IDENT_CURRENT") || t.is_kw("OBJECT_ID")) &&
      k + 1 < toks.length() &&
      toks[k + 1].is_punct("(") {
      return true
    }
  }
  false
}

///|
/// `text.to_upper().contains(word)` for an upper-case ASCII `word` without
/// copying `text`: ASCII letters, dotless i and long s are the characters
/// that upper-case to ASCII letters.
fn contains_ascii_upper(text : String, word : String) -> Bool {
  let n = text.length()
  let m = word.length()
  for i in 0..<(n - m + 1) {
    let mut j = 0
    while j < m {
      let c = text.code_unit_at(i + j).to_int()
      let u = match c {
        0x131 => 'I'.to_int()
        0x17F => 'S'.to_int()
        _ if c >= 'a'.to_int() && c <= 'z'.to_int() => c - 32
        _ => c
      }
      if u != word.code_unit_at(j).to_int() {
        break
      }
      j += 1
    }
    if j == m {
      return true
    }
  }
  false
}
