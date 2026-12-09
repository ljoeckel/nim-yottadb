import std/[algorithm, unittest]
import yottadb

# Systematic QueryItr/OrderItr coverage. The expression forms Query/Order are
# covered in `dsl_test.nim`.

const
  ITER = 10
  REF_KEYS = @["^hello(0)", "^hello(1)", "^hello(1,1)", "^hello(2)", "^hello(3)",
               "^hello(4)", "^hello(5)", "^hello(6)", "^hello(7)", "^hello(8)",
               "^hello(9)"]
  REF_SUBS = @[@["0"], @["1"], @["1", "1"], @["2"], @["3"], @["4"], @["5"],
               @["6"], @["7"], @["8"], @["9"]]
  REF_VALS = @["0", "1", "11", "2", "3", "4", "5", "6", "7", "8", "9"]
  REF_SUBS_ROOT = @[@["0"], @["1"], @["2"], @["3"], @["4"], @["5"], @["6"],
                    @["7"], @["8"], @["9"]]

proc setup() =
  Kill: ^hello
  for id in 0..<ITER:
    Set: ^hello(id) = id
  Set: ^hello(1, 1) = 11


proc testQueryItrForms() =
  var keys: seq[string]
  for key in QueryItr ^hello:
    keys.add key
  assert keys == REF_KEYS

  var subs: seq[seq[string]]
  for s in QueryItr ^hello.keys:
    subs.add s
  assert subs == REF_SUBS

  var vals: seq[string]
  for v in QueryItr ^hello.val:
    vals.add v
  assert vals == REF_VALS

  var kvs: seq[(string, string)]
  for kv in QueryItr ^hello.kv:
    kvs.add kv
  assert kvs.len == REF_KEYS.len
  for i in 0..<kvs.len:
    assert kvs[i] == (REF_KEYS[i], REF_VALS[i])

  var svs: seq[(seq[string], string)]
  for sv in QueryItr ^hello.sv:
    svs.add sv
  assert svs.len == REF_SUBS.len
  for i in 0..<svs.len:
    assert svs[i] == (REF_SUBS[i], REF_VALS[i])

  var count = 0
  for cnt in QueryItr ^hello.count:
    inc count
    assert cnt == REF_KEYS.len
  assert count == 1


proc testQueryItrReverse() =
  var keys: seq[string]
  for key in QueryItr ^hello.reverse:
    keys.add key
  assert keys == REF_KEYS.reversed

  var subs: seq[seq[string]]
  for s in QueryItr ^hello.keys.reverse:
    subs.add s
  assert subs == REF_SUBS.reversed

  var vals: seq[string]
  for v in QueryItr ^hello.val.reverse:
    vals.add v
  assert vals == REF_VALS.reversed

  var kvs: seq[(string, string)]
  for kv in QueryItr ^hello.kv.reverse:
    kvs.add kv
  assert kvs.len == REF_KEYS.len
  for i in 0..<kvs.len:
    assert kvs[i] == (REF_KEYS[^(i+1)], REF_VALS[^(i+1)])

  var cnt = 0
  for c in QueryItr ^hello.count.reverse:
    assert c == REF_KEYS.len
    inc cnt
  assert cnt == 1


proc testQueryItrStart() =
  # start after an existing node
  var keys: seq[string]
  for key in QueryItr ^hello(5):
    keys.add key
  assert keys == REF_KEYS[7..^1]

  var subs: seq[seq[string]]
  for s in QueryItr ^hello(5).keys:
    subs.add s
  assert subs == REF_SUBS[7..^1]

  # empty ranges
  var n = 0
  for key in QueryItr ^hello(9):
    inc n
  assert n == 0
  n = 0
  for key in QueryItr ^NOTEXIST:
    inc n
  assert n == 0
  for cnt in QueryItr ^NOTEXIST.count:
    assert cnt == 0


proc testOrderItrForms() =
  var subs: seq[string]
  for s in OrderItr ^hello:
    subs.add s
  assert subs == @["0", "1", "2", "3", "4", "5", "6", "7", "8", "9"]

  var keys: seq[string]
  for k in OrderItr ^hello.key:
    keys.add k
  assert keys.len == ITER
  assert keys[0] == "^hello(0)"
  assert keys[^1] == "^hello(9)"

  var keysubs: seq[seq[string]]
  for s in OrderItr ^hello.keys:
    keysubs.add s
  assert keysubs == REF_SUBS_ROOT

  var vals: seq[string]
  for v in OrderItr ^hello.val:
    vals.add v
  assert vals == @["0", "1", "2", "3", "4", "5", "6", "7", "8", "9"]

  var kvs: seq[(string, string)]
  for kv in OrderItr ^hello.kv:
    kvs.add kv
  assert kvs.len == ITER
  for i in 0..<ITER:
    assert kvs[i] == ($i, $i)

  var svs: seq[(seq[string], string)]
  for sv in OrderItr ^hello.sv:
    svs.add sv
  assert svs.len == ITER
  for i in 0..<ITER:
    assert svs[i] == (@[$i], $i)

  var count = 0
  for cnt in OrderItr ^hello.count:
    inc count
    assert cnt == ITER
  assert count == 1


proc testOrderItrChildren() =
  # only the child of ^hello(1)
  var subs: seq[string]
  for s in OrderItr ^hello(1, ""):
    subs.add s
  assert subs == @["1"]

  # a subscript coming from a variable addresses the node: its children are
  # iterated, exactly like the explicit trailing ""
  let one = 1
  var implicitSubs: seq[string]
  for s in OrderItr ^hello(one):
    implicitSubs.add s
  assert implicitSubs == @["1"]

  # a literal subscript addresses the node as well: its children are iterated
  var literalSubs: seq[string]
  for s in OrderItr ^hello(1):
    literalSubs.add s
  assert literalSubs == @["1"]

  # a literal key without children stays the start point of the traversal
  var nextSubs: seq[string]
  for s in OrderItr ^hello(5):
    nextSubs.add s
  assert nextSubs == @["6", "7", "8", "9"]

  var keys: seq[string]
  for k in OrderItr ^hello(1, "").key:
    keys.add k
  assert keys == @["^hello(1,1)"]

  var keysubs: seq[seq[string]]
  for s in OrderItr ^hello(1, "").keys:
    keysubs.add s
  assert keysubs == @[@["1", "1"]]

  var vals: seq[string]
  for v in OrderItr ^hello(1, "").val:
    vals.add v
  assert vals == @["11"]

  var kvs: seq[(string, string)]
  for kv in OrderItr ^hello(1, "").kv:
    kvs.add kv
  assert kvs == @[("1", "11")]

  var svs: seq[(seq[string], string)]
  for sv in OrderItr ^hello(1, "").sv:
    svs.add sv
  assert svs == @[(@["1", "1"], "11")]

  for cnt in OrderItr ^hello(1, "").count:
    assert cnt == 1

  # a node without children yields nothing
  var n = 0
  for s in OrderItr ^hello(0, ""):
    inc n
  assert n == 0
  for cnt in OrderItr ^hello(0, "").count:
    assert cnt == 0
  n = 0
  for s in OrderItr ^NOTEXIST:
    inc n
  assert n == 0


proc testOrderItrReverse() =
  var subs: seq[string]
  for s in OrderItr ^hello.reverse:
    subs.add s
  assert subs == @["9", "8", "7", "6", "5", "4", "3", "2", "1", "0"]

  var keys: seq[string]
  for k in OrderItr ^hello.key.reverse:
    keys.add k
  assert keys[0] == "^hello(9)"
  assert keys[^1] == "^hello(0)"

  var keysubs: seq[seq[string]]
  for s in OrderItr ^hello.keys.reverse:
    keysubs.add s
  assert keysubs == REF_SUBS_ROOT.reversed

  var vals: seq[string]
  for v in OrderItr ^hello.val.reverse:
    vals.add v
  assert vals == @["9", "8", "7", "6", "5", "4", "3", "2", "1", "0"]

  var cnt = 0
  for c in OrderItr ^hello.count.reverse:
    assert c == ITER
    inc cnt
  assert cnt == 1


proc testIndirection() =
  let gblname = "^hello"

  var keys: seq[string]
  for key in QueryItr @gblname:
    keys.add key
  assert keys == REF_KEYS

  var cnt = 0
  for c in QueryItr @gblname.count:
    assert c == REF_KEYS.len
    inc cnt
  assert cnt == 1

  # start after a subscript passed to the indirection
  cnt = 0
  for key in QueryItr @gblname(5):
    inc cnt
  assert cnt == 4

  cnt = 0
  for c in OrderItr @gblname.count:
    assert c == ITER
    inc cnt
  assert cnt == 1

  # a literal subscript is the start point of the traversal
  cnt = 0
  for s in OrderItr @gblname(5):
    inc cnt
  assert cnt == 4

  # a subscript from a variable addresses the node: iterate its children
  let one = 1
  cnt = 0
  for s in OrderItr @gblname(one):
    assert s == "1"
    inc cnt
  assert cnt == 1

  # two subscripts: the last (literal) one is the start point inside ^hello(1)
  cnt = 0
  for s in OrderItr @gblname(1, "0"):
    assert s == "1"
    inc cnt
  assert cnt == 1


when isMainModule:
    setup()
    test "QueryItr forms": testQueryItrForms()
    test "QueryItr reverse": testQueryItrReverse()
    test "QueryItr start": testQueryItrStart()
    test "OrderItr forms": testOrderItrForms()
    test "OrderItr children": testOrderItrChildren()
    test "OrderItr reverse": testOrderItrReverse()
    test "Indirection": testIndirection()
