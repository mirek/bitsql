///|
#derive(Debug, Eq)
pub(all) enum ProcRef {
  Name(String)
  Id(Int32) // 10 sp_executesql, 11 sp_prepare, 12 sp_execute, 13 sp_prepexec, 15 sp_unprepare
}

///|
#derive(Debug)
pub(all) struct RpcParam {
  name : String // includes '@', may be empty for positional
  by_ref : Bool // OUTPUT
  default_value : Bool
  type_info : TypeInfo
  value : WireValue
  /// Table-valued parameter (TVP_TYPE 0xF3); `type_info` is then `Null`
  /// and `value` Null.
  tvp : Tvp?
}

///|
#derive(Debug)
pub(all) struct RpcCall {
  proc : ProcRef
  option_flags : Int32
  params : Array[RpcParam]
}

///|
#derive(Debug)
pub(all) struct RpcRequest {
  headers : Headers
  calls : Array[RpcCall]
}

///|
/// Canonical lowercase name for well-known procedure ids, so dispatch can
/// treat `Id(10)` and `Name("sp_executesql")` the same way.
pub fn ProcRef::canonical_name(self : ProcRef) -> String {
  match self {
    Name(n) => n.to_lower()
    Id(10) => "sp_executesql"
    Id(11) => "sp_prepare"
    Id(12) => "sp_execute"
    Id(13) => "sp_prepexec"
    Id(15) => "sp_unprepare"
    Id(n) => "#proc\{n}"
  }
}

///|
/// 8016 for a zero maximum length on a variable-length string or binary
/// parameter (tedious sends an empty Buffer as varbinary with max length 0).
/// The state names the type (captured, corpus orm/rpc-stream-errors).
fn check_param_type_info(
  ti : TypeInfo,
  ordinal : Int32,
  name : String,
) -> Unit raise TdsError {
  let state = match ti {
    BigVarBinary(0) => 38
    BigBinary(0) => 39
    BigVarChar(0, _) => 40
    BigChar(0, _) => 41
    NVarChar(0, _) => 42
    NChar(0, _) => 43
    _ => return
  }
  let code = ti.type_byte().to_string(radix=16).to_upper()
  raise RpcStream(
    8016,
    state,
    "The incoming tabular data stream (TDS) remote procedure call (RPC) protocol stream is incorrect. Parameter \{ordinal} (\"\{name}\"): Data type 0x\{code} has an invalid data length or metadata length.",
  )
}

///|
pub fn decode_rpc(payload : BytesView) -> RpcRequest raise TdsError {
  let r = Reader::new(payload)
  let headers = read_all_headers(r)
  let calls = []
  while !r.at_end() {
    let len = r.u16le()
    let proc = if len == 0xFFFF {
      ProcRef::Id(r.u16le())
    } else {
      ProcRef::Name(r.ucs2(len))
    }
    let option_flags = r.u16le()
    let params = []
    while !r.at_end() {
      let peek = r.data[r.pos].to_int()
      if peek == 0xFF || peek == 0xFE || peek == 0x80 {
        r.skip(1)
        break
      }
      let name = r.b_varchar()
      let status = r.u8()
      if !r.at_end() && r.data[r.pos].to_int() == 0xF3 {
        r.skip(1)
        let tvp = read_tvp(r)
        params.push({
          name,
          by_ref: (status & 1) != 0,
          default_value: (status & 2) != 0,
          type_info: Null,
          value: Null,
          tvp: Some(tvp),
        })
        continue
      }
      let type_info = read_type_info(r)
      check_param_type_info(type_info, params.length() + 1, name)
      let value = read_value(r, type_info)
      params.push({
        name,
        by_ref: (status & 1) != 0,
        default_value: (status & 2) != 0,
        type_info,
        value,
        tvp: None,
      })
    }
    calls.push({ proc, option_flags, params, })
  }
  { headers, calls, }
}
