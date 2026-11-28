///|
/// Instance settings reside in master so configured values participate in
/// the same multi-database transactions and request snapshots as other data.
pub fn Db::configuration(self : Db, id : Int32) -> (Int32, Int32)? {
  self.configurations.get(id)
}

///|
pub fn Db::set_configuration(
  self : Db,
  id : Int32,
  configured : Int32,
  active : Int32,
) -> Db {
  { ..self, configurations: self.configurations.add(id, (configured, active)), }
}
