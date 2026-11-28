///|
/// Select the closest sample row to the oracle's running average. The caller
/// supplies the repeatable sample in source scan order.
pub fn vector_seed(
  sample : Array[(Int32, @types.VectorData)],
  metric : VectorMetric,
) -> Int32? raise @types.SqlError {
  if sample.is_empty() {
    return None
  }
  // Float16 builds select the first sample row rather than averaging it.
  if sample[0].1.base() == @types.Float16 {
    return Some(sample[0].0)
  }
  let mean = match @types.vector_running_average(sample.map(pair => pair.1)) {
    Some(vector) => vector
    None => return None
  }
  let mut selected : (Int32, Double)? = None
  for (key, vector) in sample {
    let distance = mean.distance(vector, metric.text())
    match selected {
      Some((_, previous)) if previous <= distance => ()
      _ => selected = Some((key, distance))
    }
  }
  selected.map(pair => pair.0)
}
