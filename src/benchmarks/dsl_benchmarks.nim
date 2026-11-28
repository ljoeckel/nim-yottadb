import std/strutils
import yottadb
import ydbutils

# DSL performance benchmarks. These are intentionally *not* part of the unit
# test suite; run them with `nimble bench` or compile this file directly.

const BENCH_MAX_RECS = 1_000_000


proc benchLocals() =
  Kill: LCL
  var rc = 0

  timed:
    echo "setvar LCL(i)"
    for i in 0..BENCH_MAX_RECS:
      Set: LCL(i) = i
  timed:
    echo "Get LCL(i)"
    var sum1, sum2 = 0
    for i in 0..BENCH_MAX_RECS:
      sum1 += i
      sum2 += Get LCL(i).int
    assert sum1 == sum2
  timed:
    echo "ydb_set LCL(i)"
    var setKey = initYdbKey("LCL")
    for i in 0..BENCH_MAX_RECS:
      setKey.setSub(0, i)
      ydb_set(setKey, $i)
  timed:
    echo "ydb_get LCL(i)"
    sum1 = 0
    sum2 = 0
    var getKey = initYdbKey("LCL")
    for i in 0..BENCH_MAX_RECS:
      sum1 += i
      getKey.setSub(0, i)
      sum2 += parseInt(ydb_get(getKey))
    assert sum1 == sum2
  timed:
    echo "Query dsl"
    var gblname = "LCL"
    for gbl in QueryItr @gblname:
      assert gbl.len > 0
  timed:
    echo "Delete nodes"
    for i in 0..BENCH_MAX_RECS:
      Killnode: LCL(i)

    gblname = "LCL"
    for gbl in QueryItr @gblname:
      assert gbl.len > 0


when isMainModule:
  benchLocals()
