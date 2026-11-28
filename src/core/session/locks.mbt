///|
/// Lock key: index key values with the collations used to compare them.
pub(all) struct LockKey {
  values : Array[@types.Value]
  colls : Array[@types.Collation?]
}

///|
fn lock_key_cmp(a : LockKey, b : LockKey) -> Int32 {
  let n = @cmp.minimum(a.values.length(), b.values.length())
  for i in 0..<n {
    let c = match (a.values[i], b.values[i]) {
      (Null, Null) => 0
      (Null, _) => -1
      (_, Null) => 1
      (x, y) => {
        let coll = if i < a.colls.length() { a.colls[i] } else { None }
        (@types.compare(x, y, collation?=coll) catch { _ => None }).unwrap_or(0)
      }
    }
    if c != 0 {
      return c
    }
  }
  a.values.length().compare(b.values.length())
}

///|
/// The deadlock victim is the session with the lowest DEADLOCK_PRIORITY
/// (the manager picks the lowest cost; ties: longest waiter).
fn new_lock_manager(
  priorities : Map[Int32, Int32],
) -> @sched.LockManager[LockKey] {
  @sched.LockManager::new(lock_key_cmp, cost=s => {
    priorities.get(s).unwrap_or(0).to_int64()
  })
}

///|
/// Raised to park the current request until a lock is granted.
priv suberror Park

///|
fn deadlock_error(spid : Int32) -> @types.SqlError {
  @types.sql_error(
    1205,
    "Transaction (Process ID \{spid}) was deadlocked on lock resources with another process and has been chosen as the deadlock victim. Rerun the transaction.",
    state=51,
    severity=13,
  )
}

///|
/// Acquires a lock for this session or parks the request (see
/// decisions.md, request restart). Only database tables (scope 0) lock.
fn Session::acquire(
  self : Session,
  resource : @sched.Resource[LockKey],
  mode : @sched.LockMode,
  duration : @sched.Duration,
) -> Unit raise {
  let me = self.rt.spid
  // autocommit statements hold their locks only for the statement
  let duration : @sched.Duration = if self.tx is None {
    Statement
  } else {
    duration
  }
  match self.server.locks.request(me, resource, mode, duration) {
    Granted => ()
    Waiting(request~) => {
      self.cancel_at_wait(Some(request))
      match self.fail_next_wait {
        Some(n) => {
          self.fail_next_wait = None
          self.server.wake_all(self.server.locks.cancel(request))
          raise self.wait_failure(n)
        }
        None => ()
      }
      if self.lock_timeout == 0 {
        self.server.wake_all(self.server.locks.cancel(request))
        raise self.wait_failure(1222)
      }
      self.waiting = Some(request)
      raise Park
    }
    Deadlock(victim~, request~) => {
      self.cancel_at_wait(request)
      if victim == me {
        raise self.wait_failure(1205)
      } else if self.fail_next_wait is Some(n) {
        // already chosen as the victim of this cycle: fail now
        self.fail_next_wait = None
        match request {
          Some(r) => self.server.wake_all(self.server.locks.cancel(r))
          None => ()
        }
        raise self.wait_failure(n)
      } else {
        // another (parked) session is the victim: it re-runs its request
        // and fails with 1205 at its waiting statement; we wait.
        self.server.victims.push(victim)
        match request {
          Some(r) => self.waiting = Some(r)
          None => ()
        }
        raise Park
      }
    }
  }
}

///|
/// 1205 (deadlock victim: the transaction is rolled back and the batch
/// ends) or 1222 (lock timeout: the statement fails).
fn Session::wait_failure(self : Session, n : Int32) -> @types.SqlError {
  if n == 1205 {
    // exec_one rolls the transaction back after reporting the error
    self.throwing = true // ends the batch
    deadlock_error(self.rt.spid)
  } else {
    let e = @types.sql_error(
      1222,
      "Lock request time out period exceeded.",
      state=51,
    )
    // statement-level; a DML statement is followed by 3621 (captured:
    // locking/lock-timeout), a SELECT is not (captured: settings/rcsi)
    if self.cur_cmd == 193 {
      e
    } else {
      self.terminated(e)
    }
  }
}

///|
fn index_colls(t : @store.Table, ix : @store.Index) -> Array[@types.Collation?] {
  ix.columns.map(c => t.columns[c.0].ty.collation())
}

///|
/// How rows of one table are identified for locking (its primary key, or
/// the row id), computed once per statement rather than per row.
priv struct RowLock {
  table : Int32
  /// Position of the primary key in `indexes`; -1 locks by row id.
  index : Int32
  cols : Array[Int32]
  colls : Array[@types.Collation?]
}

///|
fn row_lock(t : @store.Table) -> RowLock {
  for i, ix in t.indexes {
    if ix.primary {
      return {
        table: t.id,
        index: i,
        cols: ix.columns.map(c => c.0),
        colls: index_colls(t, ix),
      }
    }
  }
  { table: t.id, index: -1, cols: [], colls: [None], }
}

///|
/// The point lock resource identifying a row: its primary key, or its row id.
fn RowLock::resource(
  self : RowLock,
  rowid : Int64,
  row : Array[@types.Value],
) -> @sched.Resource[LockKey] {
  let values = if self.index < 0 {
    [@types.Value::BigInt(rowid)]
  } else {
    self.cols.map(c => row[c])
  }
  Key(table=self.table, index=self.index, { values, colls: self.colls, })
}

///|
/// X locks on rows a DML statement modifies (database tables only).
fn[R] Session::lock_rows(
  self : Session,
  target : Target,
  rows : Array[R],
  rowid : (R) -> Int64,
  row : (R) -> Array[@types.Value],
) -> Unit raise {
  if !is_db_scope(target.scope) {
    return
  }
  self.check_snapshot_allowed()
  let rl = row_lock(target.table)
  for r in rows {
    self.acquire(rl.resource(rowid(r), row(r)), X, Transaction)
  }
}

///|
/// Lock mode implied by table hints of a read, if any.
fn hint_lock(hints : Array[@ast.TableHint]) -> (@sched.LockMode, Bool)? {
  let names = hints.map(h => h.name.to_upper())
  let range = names.contains("HOLDLOCK") || names.contains("SERIALIZABLE")
  if names.contains("XLOCK") || names.contains("TABLOCKX") {
    Some((X, range))
  } else if names.contains("UPDLOCK") {
    Some((U, range))
  } else if range {
    Some((S, true))
  } else {
    None
  }
}

///|
/// Point key of `t`'s primary key fixed by equalities in `where_`
/// (`pk = <expr without columns>` conjuncts), evaluated now.
fn Session::pk_point(
  self : Session,
  t : @store.Table,
  alias_ : String,
  where_ : @ast.Expr?,
) -> (Int32, LockKey)? raise {
  guard where_ is Some(w) else { return None }
  // which conjunct gives each key column depends only on the (immutable)
  // table, the alias and the WHERE: kept for a repeated statement
  let (pk_i, keys) = match self.pk_memo {
    Some(m) if physical_equal(m.table, t) &&
      physical_equal(m.where_, w) &&
      m.alias_ == alias_ => (m.index, m.keys)
    _ =>
      match pk_point_keys(t, alias_, w) {
        Some((pk_i, keys)) => {
          self.pk_memo = Some({
            table: t,
            alias_,
            where_: w,
            index: pk_i,
            keys,
          })
          (pk_i, keys)
        }
        None => return None
      }
  }
  let pk = t.indexes[pk_i]
  let values = []
  for k, c in pk.columns {
    match keys[k] {
      Some(e) => {
        let (v, ty) = match e.kind {
          // a variable binds to its slot (and passes the binder's SET option
          // checks unless NUMERIC_ROUNDABORT meets a rounding type)
          Var(name) if self.frame().vars.get(name.to_lower()) is Some(info) &&
            !(self.bind_options().numeric_roundabort &&
            @bind.rounding_type(info.ty)) =>
            (self.frame().values[info.slot], info.ty)
          _ => self.eval(e)
        }
        values.push(@types.cast(v, ty, t.columns[c.0].ty))
      }
      None => return None
    }
  }
  Some((pk_i, { values, colls: index_colls(t, pk), }))
}

///|
/// `pk_point`'s analysis of a statement.
priv struct PkPointMemo {
  table : @store.Table
  alias_ : String
  where_ : @ast.Expr
  index : Int32
  keys : Array[@ast.Expr?]
}

///|
/// The primary key's position and, per key column in order, the `col =
/// expr` conjunct of `w` that pins it (None: none does).
fn pk_point_keys(
  t : @store.Table,
  alias_ : String,
  w : @ast.Expr,
) -> (Int32, Array[@ast.Expr?])? {
  let pk_i = match t.indexes.search_by(ix => ix.primary) {
    Some(i) => i
    None => return None
  }
  let pk = t.indexes[pk_i]
  let conj = []
  fn split(e : @ast.Expr) -> Unit {
    match e.kind {
      And(a, b) => {
        split(a)
        split(b)
      }
      Paren(a) => split(a)
      _ => conj.push(e)
    }
  }

  split(w)
  let keys = []
  for c in pk.columns {
    let col = t.columns[c.0].name.to_lower()
    let mut found : @ast.Expr? = None
    for e in conj {
      guard e.kind is Compare(Eq, l, r) else { continue }
      let name_of = (x : @ast.Expr) => {
        match x.kind {
          Column(parts) => {
            let n = parts[parts.length() - 1].name.to_lower()
            let q = if parts.length() >= 2 {
              parts[parts.length() - 2].name.to_lower()
            } else {
              ""
            }
            if n == col && (q == "" || q == alias_ || q == t.name.to_lower()) {
              true
            } else {
              false
            }
          }
          _ => false
        }
      }
      if name_of(l) && !mentions_column(r) {
        found = Some(r)
      } else if name_of(r) && !mentions_column(l) {
        found = Some(l)
      }
    }
    keys.push(found)
  }
  Some((pk_i, keys))
}

///|
fn mentions_column(e : @ast.Expr) -> Bool {
  let mut found = false
  walk_expr(e, x => if x.kind is Column(_) { found = true })
  found
}

///|
/// Read lock for a table reference: (mode, duration), or None (NOLOCK,
/// READ UNCOMMITTED, SNAPSHOT). Unhinted reads take S for the statement under
/// READ COMMITTED and for the transaction under REPEATABLE READ/SERIALIZABLE.
/// With READ_COMMITTED_SNAPSHOT on, READ COMMITTED reads take no lock and
/// read the last committed state (the statement-start rebase of
/// `refresh_tx`); the READCOMMITTEDLOCK hint restores the S lock.
fn Session::read_lock(
  self : Session,
  hints : Array[@ast.TableHint],
) -> (@sched.LockMode, @sched.Duration)? {
  let names = hints.map(h => h.name.to_upper())
  match hint_lock(hints) {
    Some((mode, _)) => return Some((mode, Transaction))
    None => ()
  }
  if names.contains("NOLOCK") || names.contains("READUNCOMMITTED") {
    return None
  }
  match self.isolation {
    "READ UNCOMMITTED" | "SNAPSHOT" => None
    "REPEATABLE READ" | "SERIALIZABLE" => Some((S, Transaction))
    _ if names.contains("READCOMMITTEDLOCK") => Some((S, Statement))
    _ if self.rcsi() => None
    _ => Some((S, Statement))
  }
}

///|
/// Takes the locks a query's reads need (database tables in FROM clauses,
/// including subqueries in WHERE): the primary-key point when the WHERE pins
/// the key by equality, otherwise the whole table (a scan).
fn Session::lock_reads(self : Session, q : @ast.Query) -> Unit raise {
  fn body(b : @ast.QueryBody) -> Unit raise {
    match b {
      Select(sel) => {
        fn visit(r : @ast.TableRef) -> Unit raise {
          match r.kind {
            Table(name, alias_~, hints~) => {
              let found = self.find_table(name)
              if found is Some((sc, _)) && is_db_scope(sc) {
                self.check_snapshot_allowed()
              }
              match (self.read_lock(hints), found) {
                (Some((mode, duration)), Some((sc, t))) if is_db_scope(sc) => {
                  let a = match alias_ {
                    Some(x) => x.name.to_lower()
                    None => t.name.to_lower()
                  }
                  let res : @sched.Resource[LockKey] = match
                    self.pk_point(t, a, sel.where_) {
                    Some((i, key)) => Key(table=t.id, index=i, key)
                    None => WholeTable(t.id)
                  }
                  self.acquire(res, mode, duration)
                }
                _ => ()
              }
            }
            Join(_, l, rr, on~, ..) => {
              visit(l)
              visit(rr)
              match on {
                Some(e) => self.lock_expr_reads(e)
                None => ()
              }
            }
            VectorSearch(v) =>
              if self.find_table(v.table) is Some((sc, t)) && is_db_scope(sc) {
                self.check_snapshot_allowed()
                if self.read_lock([]) is Some((mode, duration)) {
                  self.acquire(WholeTable(t.id), mode, duration)
                }
              }
            Derived(q, ..) => self.lock_reads(q)
            _ => ()
          }
        }

        for r in sel.from {
          visit(r)
        }
        match sel.where_ {
          Some(w) => self.lock_expr_reads(w)
          None => ()
        }
      }
      SetOperation(_, l, r) => {
        body(l)
        body(r)
      }
      Nested(q) => self.lock_reads(q)
    }
  }

  body(q.body)
}

///|
/// Read locks of the subqueries inside an expression.
fn Session::lock_expr_reads(self : Session, e : @ast.Expr) -> Unit raise {
  let queries = []
  walk_expr(e, x => {
    match x.kind {
      Subquery(q) | Exists(q) => queries.push(q)
      InQuery(_, q, ..) => queries.push(q)
      _ => ()
    }
  })
  for q in queries {
    self.lock_reads(q)
  }
}
