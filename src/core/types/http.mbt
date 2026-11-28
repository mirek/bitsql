///|
/// Pure HTTP effect description. The host performs transport and retries;
/// the engine records the completed response for deterministic replay.
#derive(Debug, Eq)
pub(all) struct HttpRequest {
  url : String
  body : String
  headers : Array[(String, String)]
  retry_count : Int32
  retry_statuses : Array[Int32]
}

///|
#derive(Debug, Eq)
pub(all) enum HttpResult {
  HttpResponse(Int32, String)
  HttpFailure(String)
}
