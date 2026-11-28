// Sort-based grouping for GROUP BY, DISTINCT, UNION/EXCEPT/INTERSECT and
// DISTINCT aggregate inputs. Equality is `same_row`'s (collation-aware,
// NULLs equal to each other); `compare_key_rows` is the total order whose ties
// are exactly that equality, so equal rows sort into adjacent runs. Results
// keep the order of first appearance the linear-search versions produced.

///|
/// Sort keys of a row's values under its columns' collations, for the
/// order of rows under DISTINCT / GROUP BY equality (`compare_key_rows`).
fn key_row(
  row : Row,
  collations : Array[@types.Collation?],
  ansi : Bool,
) -> Array[@types.SortKey] {
  row.mapi((i, v) => @types.sort_key(v, collation?=collations[i], ansi~))
}

///|
/// Order of rows under DISTINCT / GROUP BY equality, on rows of `key_row`
/// keys made with the same arguments: column by column, NULL before any
/// value, values by `@types.compare` under the column's collation. 0
/// exactly when `same_row` holds for the rows.
fn compare_key_rows(
  a : Array[@types.SortKey],
  b : Array[@types.SortKey],
  collations : Array[@types.Collation?],
  ansi : Bool,
) -> Int32 raise @types.SqlError {
  for i in 0..<a.length() {
    let c = @types.compare_sort_keys(
      a[i],
      b[i],
      collation?=collations[i],
      ansi~,
    )
    if c != 0 {
      return c
    }
  }
  0
}

///|
/// Positions of key rows sorted by `compare_key_rows`, ties by position.
fn sort_key_rows(
  keys : Array[Array[@types.SortKey]],
  collations : Array[@types.Collation?],
  ansi : Bool,
) -> Array[Int32] raise @types.SqlError {
  let order = Array::makei(keys.length(), i => i)
  let mut failure : @types.SqlError? = None
  stable_sort_by(order, (x, y) => {
    let c = compare_key_rows(keys[x], keys[y], collations, ansi) catch {
      e => {
        failure = Some(e)
        0
      }
    }
    if c != 0 {
      c
    } else {
      x.compare(y)
    }
  })
  if failure is Some(e) {
    raise e
  }
  order
}

///|
/// Whether every column of the key rows holds one exact key kind (NULLs
/// aside), so `Eq` / `Hash` on key rows is `compare_key_rows(..) == 0`
/// and no comparison could raise.
fn hashable_key_rows(keys : Array[Array[@types.SortKey]]) -> Bool {
  guard keys.length() > 0 else { return false }
  let width = keys[0].length()
  for c in 0..<width {
    let mut kind = 0
    for r in keys {
      let k = r[c].exact_kind()
      if k < 0 || (k > 0 && kind > 0 && k != kind) {
        return false
      }
      if k > 0 {
        kind = k
      }
    }
  }
  true
}

///|
/// Group ids of a flat column, without a key array per value: integer
/// values hashed as Int64 (KeyInt equality), other exact sort keys hashed
/// directly; NULLs form one group. None when the column has inexact keys or
/// mixed key kinds (the caller's general path decides those). Also returns
/// the canonical keys already computed at representative input positions, or
/// an empty array for integer/default-collation compact text paths.
fn single_value_ids(
  values : Array[@types.Value],
  collation : @types.Collation?,
  ansi : Bool,
) -> (Array[Int32], Int32, Array[@types.SortKey])? {
  let n = values.length()
  let ids = Array::make(n, 0)
  let mut count = 0
  let mut null_id = -1
  if values
    .iter()
    .all(v => v is (Null | TinyInt(_) | SmallInt(_) | Int(_) | BigInt(_))) {
    let seen = IntTable::new(16)
    for i, v in values {
      if v is Null {
        if null_id < 0 {
          null_id = count
          count += 1
        }
        ids[i] = null_id
        continue
      }
      let k = v.int64_or(0L)
      let id = seen.get(k)
      if id >= 0 {
        ids[i] = id
      } else {
        ids[i] = count
        seen.set(k, count)
        count += 1
      }
    }
    return Some((ids, count, []))
  }
  if compact_words(values, collation, ansi) is Some(words) {
    let seen = IntTable::new(n)
    for i, v in values {
      if v is Null {
        if null_id < 0 {
          null_id = count
          count += 1
        }
        ids[i] = null_id
      } else {
        let id = seen.get(words[i])
        if id >= 0 {
          ids[i] = id
        } else {
          ids[i] = count
          seen.set(words[i], count)
          count += 1
        }
      }
    }
    return Some((ids, count, []))
  }
  let ks = Array::make(n, @types.sort_key(Null))
  let mut kind = 0
  // Store representative row positions in unboxed slots. Each incoming key
  // is hashed once, and a new group uses the same probe that found its empty
  // slot (no boxed Map entry or second lookup to insert it).
  let mut capacity = 16
  while capacity < n * 2 {
    capacity *= 2
  }
  let slots = FixedArray::make(capacity, -1)
  let mask = capacity - 1
  // Exact text repeats can reuse a group without allocating another collation
  // key. Wait for observed duplication: an unconditional cache penalizes
  // unique input. Stop using it if the distribution subsequently changes.
  let mut raw_cache : Map[String, Int32]? = None
  let mut next_probe = 1024
  let mut probes = 0
  let mut hits = 0
  for i, v in values {
    if i == next_probe {
      next_probe = if next_probe > n / 2 { n } else { next_probe * 2 }
      // Seeding revisits the prefix: leave at least as much input to reuse it.
      if kind == 3 && count * 4 < i * 3 && n - i >= i {
        let cache : Map[String, Int32] = Map([])
        for j in 0..<i {
          if values[j] is String(s) {
            cache[s] = ids[j]
          }
        }
        raw_cache = Some(cache)
        next_probe = n
      }
    }
    if raw_cache is Some(cache) && v is String(s) {
      let id = cache.get(s).unwrap_or(-1)
      probes += 1
      if id >= 0 {
        hits += 1
      }
      if probes == 1024 {
        if hits < 128 {
          raw_cache = None
        }
        probes = 0
        hits = 0
      }
      if id >= 0 {
        ids[i] = id
        continue
      }
    }
    let k = @types.sort_key(v, collation?, ansi~)
    let x = k.exact_kind()
    if x < 0 || (x > 0 && kind > 0 && x != kind) {
      return None
    }
    if x > 0 {
      kind = x
    }
    let mut slot = exact_key_hash(k) & mask
    while slots[slot] >= 0 && ks[slots[slot]] != k {
      slot = (slot + 1) & mask
    }
    if slots[slot] >= 0 {
      ids[i] = ids[slots[slot]]
    } else {
      slots[slot] = i
      ks[i] = k
      ids[i] = count
      count += 1
    }
    if raw_cache is Some(cache) && v is String(s) {
      cache[s] = ids[i]
    }
  }
  Some((ids, count, ks))
}

///|
/// Group number of every key row: rows that are `same_row`-equal share a
/// group, and groups are numbered in order of first appearance (the first
/// row is in group 0, the next row not equal to it in group 1, ...).
/// Returns (group per row, number of groups). Hashes exact sort keys when
/// every column has them, else O(n log n) comparisons.
fn group_ids(
  keys : Array[Row],
  collations : Array[@types.Collation?],
  ansi~ : Bool = false,
) -> (Array[Int32], Int32) raise @types.SqlError {
  let n = keys.length()
  if n > 0 && keys[0].length() == 1 {
    match single_value_ids(keys.map(r => r[0]), collations[0], ansi) {
      Some((ids, count, _)) => return (ids, count)
      None => ()
    }
  }
  group_ids_general(keys, collations, ansi)
}

///|
/// General comparison path after single-column exact grouping is unavailable.
fn group_ids_general(
  keys : Array[Row],
  collations : Array[@types.Collation?],
  ansi : Bool,
) -> (Array[Int32], Int32) raise @types.SqlError {
  let n = keys.length()
  let ks = keys.map(r => key_row(r, collations, ansi))
  if hashable_key_rows(ks) {
    let seen : Map[Array[@types.SortKey], Int32] = Map([])
    let ids = Array::make(n, 0)
    for i, k in ks {
      match seen.get(k) {
        Some(id) => ids[i] = id
        None => {
          ids[i] = seen.length()
          seen.set(k, ids[i])
        }
      }
    }
    return (ids, seen.length())
  }
  let order = sort_key_rows(ks, collations, ansi)
  // each row's run leader: the first (smallest) position of its run
  let leader = Array::make(n, 0)
  let mut start = 0
  for k in 0..<n {
    if k > 0 &&
      compare_key_rows(ks[order[k - 1]], ks[order[k]], collations, ansi) != 0 {
      start = k
    }
    leader[order[k]] = order[start]
  }
  let ids = Array::make(n, 0)
  let mut count = 0
  for i in 0..<n {
    // leader[i] <= i, so a leader is numbered before its followers
    if leader[i] == i {
      ids[i] = count
      count += 1
    } else {
      ids[i] = ids[leader[i]]
    }
  }
  (ids, count)
}

///|
/// DISTINCT over rows: the first row of each group, in order of first
/// appearance, with `prefer_representative` applied over the group's later
/// rows (copies; the input rows are not modified).
fn distinct_rows(
  rows : Array[Row],
  collations : Array[@types.Collation?],
) -> Array[Row] raise @types.SqlError {
  let (ids, _) = group_ids(rows, collations)
  let out : Array[Row] = []
  for i, row in rows {
    if ids[i] == out.length() {
      out.push(row.copy())
    } else {
      prefer_representative(out[ids[i]], row)
    }
  }
  out
}

///|
/// A set of rows for membership tests under `same_row` equality: hashed
/// exact keys when every column has them (a probe row with another key
/// kind is compared row by row), else binary search over sorted keys.
priv struct RowSet {
  // Single integer column: membership, NULL presence, original values for
  // conversion-aware probes of another kind (including their error order).
  integer : (IntTable, Bool, Array[@types.Value])?
  sorted : Array[Array[@types.SortKey]]
  hashed : Set[Array[@types.SortKey]]?
  // exact key kind per column (0 when every key is NULL)
  kinds : Array[Int32]
  collations : Array[@types.Collation?]
}

///|
fn RowSet::new(
  rows : Array[Row],
  collations : Array[@types.Collation?],
  integer_fast~ : Bool = true,
) -> RowSet raise @types.SqlError {
  if integer_fast &&
    collations.length() == 1 &&
    rows
    .iter()
    .all(r => r[0] is (Null | TinyInt(_) | SmallInt(_) | Int(_) | BigInt(_))) {
    let table = IntTable::new(16)
    let mut has_null = false
    let values = rows.map(r => r[0])
    for v in values {
      if v is Null {
        has_null = true
      } else {
        table.set(v.int64_or(0L), 0)
      }
    }
    return {
      integer: Some((table, has_null, values)),
      sorted: [],
      hashed: None,
      kinds: [],
      collations,
    }
  }
  let keys = rows.map(r => key_row(r, collations, false))
  let hashed = if hashable_key_rows(keys) {
    Some(Set::from_array(keys))
  } else {
    None
  }
  let kinds = Array::make(collations.length(), 0)
  if hashed is Some(_) {
    for r in keys {
      for c, k in r {
        if kinds[c] == 0 {
          kinds[c] = k.exact_kind()
        }
      }
    }
  }
  // hashed sets keep their rows unsorted (probes of another kind scan)
  let sorted = if hashed is Some(_) {
    keys
  } else {
    let order = sort_key_rows(keys, collations, false)
    order.map(i => keys[i])
  }
  { integer: None, sorted, hashed, kinds, collations, }
}

///|
fn RowSet::contains(self : RowSet, row : Row) -> Bool raise @types.SqlError {
  if self.integer is Some((table, has_null, values)) {
    match row[0] {
      Null => return has_null
      TinyInt(_) | SmallInt(_) | Int(_) | BigInt(_) =>
        return table.get(row[0].int64_or(0L)) >= 0
      _ => {
        let collation = self.collations[0]
        let probe = @types.sort_key(row[0], collation?)
        for v in values {
          if @types.compare_sort_keys(
              @types.sort_key(v, collation?),
              probe,
              collation?,
            ) ==
            0 {
            return true
          }
        }
        return false
      }
    }
  }
  let probe = key_row(row, self.collations, false)
  if self.hashed is Some(set) {
    if self.kinds_match(probe) {
      return set.contains(probe)
    }
    for k in self.sorted {
      if compare_key_rows(k, probe, self.collations, false) == 0 {
        return true
      }
    }
    return false
  }
  let mut lo = 0
  let mut hi = self.sorted.length()
  while lo < hi {
    let mid = (lo + hi) / 2
    let c = compare_key_rows(self.sorted[mid], probe, self.collations, false)
    if c == 0 {
      return true
    } else if c < 0 {
      lo = mid + 1
    } else {
      hi = mid
    }
  }
  false
}

///|
/// Whether hashing answers for `probe`: each column's key is NULL or of
/// the set's kind in that column.
fn RowSet::kinds_match(self : RowSet, probe : Array[@types.SortKey]) -> Bool {
  for c, k in probe {
    let kind = k.exact_kind()
    if kind < 0 || (kind > 0 && self.kinds[c] > 0 && self.kinds[c] != kind) {
      return false
    }
  }
  true
}

///|
/// Hash only the equality payload, without allocating a generic Hasher.
/// Slot collisions still use SortKey equality; callers admit exact kinds only.
fn exact_key_hash(key : @types.SortKey) -> Int32 {
  let mut h = 2166136261U
  match key {
    KeyNull => ()
    KeyInt(x, _) | KeyTicks(x, _) => {
      h = (h ^ x.to_int().reinterpret_as_uint()) * 16777619U
      h = (h ^ (x >> 32).to_int().reinterpret_as_uint()) * 16777619U
    }
    KeyText(ws, _) =>
      for w in ws {
        h = (h ^ w.reinterpret_as_uint()) * 16777619U
      }
    KeyValue(_) => ()
  }
  // Spread high payload bits into the low bits used by the slot mask.
  h = (h ^ (h >> 16)) * 0x85EBCA6BU
  h = (h ^ (h >> 13)) * 0xC2B2AE35U
  (h ^ (h >> 16)).reinterpret_as_int()
}

///|
/// Single-column projection followed by DISTINCT, without intermediate rows.
/// An initially empty `prepared` receives one exact canonical key per output
/// row on the fast path; fallback leaves it empty, so sorting rekeys the rows.
fn distinct_values(
  values : Array[@types.Value],
  collation : @types.Collation?,
  prepared~ : Array[@types.SortKey]? = None,
) -> Array[Row] raise @types.SqlError {
  let (ids, canonical) = match single_value_ids(values, collation, false) {
    Some((ids, _, keys)) => (ids, Some(keys))
    None => {
      if prepared is Some(out) {
        out.clear()
      }
      (group_ids_general(values.map(v => [v]), [collation], false).0, None)
    }
  }
  let out : Array[Row] = []
  for i, value in values {
    if ids[i] == out.length() {
      out.push([value])
      if prepared is Some(keys) && canonical is Some(source) {
        keys.push(
          if source.is_empty() {
            @types.sort_key(value)
          } else {
            source[i]
          },
        )
      }
    } else {
      let kept = out[ids[i]]
      match (kept[0], value) {
        (String(a), String(b)) if code_unit_less(b, a) => kept[0] = value
        _ => ()
      }
    }
  }
  out
}
