import std/unittest
import yottadb

proc setup() =
    Kill:
        ^tmp2
        ^images
    Set:
        ^tmp2(1)=0
        ^tmp2(1,1)=1
        ^tmp2(1,2,"a","b")=2
        ^tmp2("a","b")=3

proc stringAndSequence() =
    let refdata1 = @[@["1"], @["1", "1"], @["1", "2", "a", "b"], @["a", "b"]]
    var dbdata: seq[seq[string]]

    for subs in QueryItr ^tmp2.keys:
      assert type(subs) is seq[string]
      dbdata.add(subs)
    assert dbdata.len == 4
    assert dbdata == refdata1

    for idx, sub in dbdata:
        let val = Get ^tmp2(sub).int
        assert idx == val

    # With indirektion
    let refdata2 = @["^tmp2(1)", "^tmp2(1,1)", "^tmp2(1,2,a,b)", "^tmp2(a,b)"]
    var dbdata2: seq[string]
    var gbl = "^tmp2"
    for gbl in QueryItr @gbl:
      dbdata2.add(gbl)
    assert dbdata2.len == 4
    assert dbdata2 == refdata2

    for idx, v in dbdata2:
        let val = Get @v.int
        assert idx == val
        assert idx == Get @v.int


proc setNextPrevTest() =
  let (id1, id2, id3) = ("users", "43", "name")
  var sub0 = @["users", "46", "name"]
  Set:
    ^test("users", "42", "name") = "Alice"
    ^test(id1, id2, id3) = "Bob"
    ^test("users", 45, "name") = "Lothar"
    ^test(sub0) = "Martina"
  
  assert "Alice" == Get ^test("users", "42", "name")
  assert "Bob" == Get ^test(id1, id2, id3)
  assert (Get ^test("users", "43", "name")) == "Bob"
  assert "Lothar" == Get ^test("users", 45, "name")
  assert "Martina" == Get ^test(sub0)

  # NEXTSUB / PREVSUB example
  var subs = Order ^test("users", "42").keys
  assert @["users", "43"] == subs
  subs = Order ^test(subs).keys.reverse
  assert @["users", "42"] == subs

  # NEXTNODE / PREVNODE example
  for subs in QueryItr ^test("users").keys:
    assert @["users", "42", "name"] == subs
    break

  subs = Order ^test("users").keys.reverse
  assert subs.len == 0

  # Query from beginning
  subs = Query ^test().keys
  assert subs.len > 0
  subs = Query ^test("xxxxxxxx").keys
  assert subs.len == 0

  # prevnode from end
  subs = Order ^test().keys.reverse
  assert subs.len > 0
  assert @["users"] == subs

proc readnext() =
  Kill: ^hello
  Set:
    ^hello("a") = "a"
    ^hello(1) = 1
    ^hello(1.5) = 1.5
    ^hello("a","1","b") = "a1b"

  let refdata:seq[Subscripts] = @[
    @["1"], @["1.5"], @["a"], @["a", "1", "b"]
  ]
  var dbdata :seq[Subscripts]
  for subs in QueryItr ^hello().keys:
    dbdata.add(subs)
  assert dbdata == refdata

proc ranges() =
  # `from -> to` walks a subscript level between two inclusive bounds
  Kill:
    ^rng
    ^rng2
    ^rngnum
  Set:
    ^rng("A") = "1"
    ^rng("B") = "2"
    ^rng("C") = "3"
    ^rng("D") = "4"
    ^rng("E") = "5"
    ^rng2("c1", "B") = "1"
    ^rng2("c1", "C") = "1"
    ^rng2("c1", "D") = "1"
    ^rng2("c2", "B") = "1"
    ^rngnum(9) = "9"
    ^rngnum(10) = "10"
    ^rngnum(11) = "11"
    ^rngnum(12) = "12"

  var got: seq[string]
  for k in OrderItr ^rng("B" -> "D"):
    got.add k
  assert got == @["B", "C", "D"], $got

  got.setLen(0)
  for k in OrderItr ^rng("B" -> "D").reverse:
    got.add k
  assert got == @["D", "C", "B"], $got

  # `..` is accepted as well
  got.setLen(0)
  for k in OrderItr ^rng("B" .. "C"):
    got.add k
  assert got == @["B", "C"], $got

  # a range of one key
  got.setLen(0)
  for k in OrderItr ^rng("B" -> "B"):
    got.add k
  assert got == @["B"], $got

  # single step: the first key of the range, reverse: the last one
  assert (Order ^rng("B" -> "D")) == "B", Order ^rng("B" -> "D")
  assert (Order ^rng("B" -> "D").reverse) == "D"
  assert (Order ^rng("X" -> "Z")) == ""
  assert (Order ^rng("B" -> "D").count) == 3
  var cnt = 0
  for c in OrderItr ^rng("B" -> "D").count:
    cnt = c
  assert cnt == 3, $cnt

  # node traversal of the same range
  got.setLen(0)
  for subs in QueryItr ^rng("B" -> "D").keys:
    got.add subs[0]
  assert got == @["B", "C", "D"], $got
  assert (Query ^rng("B" -> "D").keys) == @["B"]
  assert (Query ^rng("B" -> "D").count) == 3

  # range on an inner level
  got.setLen(0)
  for city in OrderItr ^rng2("c1", "B" -> "C"):
    got.add city
  assert got == @["B", "C"], $got

  # bounds are compared in YottaDB collation: 9 < 10 < 11
  got.setLen(0)
  for k in OrderItr ^rngnum(9 -> 11):
    got.add k
  assert got == @["9", "10", "11"], $got

proc filters() =
  # `rx".."` keeps only the keys matching the regular expression
  Kill:
    ^flt
    ^flt2
  Set:
    ^flt("Berlin") = "1"
    ^flt("Bremen") = "2"
    ^flt("Hamburg") = "3"
    ^flt("München") = "4"
    ^flt2("c1", "Berlin") = "1"
    ^flt2("c1", "Bremen") = "1"
    ^flt2("c1", "Hamburg") = "1"

  var got: seq[string]
  for city in OrderItr ^flt(rx"^B"):
    got.add city
  assert got == @["Berlin", "Bremen"], $got

  got.setLen(0)
  for city in OrderItr ^flt(rx"^B").reverse:
    got.add city
  assert got == @["Bremen", "Berlin"], $got

  # filter and range combined (rex".." works as well)
  got.setLen(0)
  for city in OrderItr ^flt("B" -> "M", rex"mm|mb"):
    got.add city
  assert got == @["Hamburg"], $got

  # single step: first key of the range that matches
  assert (Order ^flt(rx"^B")) == "Berlin", Order ^flt(rx"^B")
  assert (Order ^flt(rx"^B").reverse) == "Bremen"
  assert (Order ^flt(rx"^X")) == ""
  assert (Order ^flt(rx"^B").count) == 2

  # node traversal
  got.setLen(0)
  for subs in QueryItr ^flt(rx"^B").keys:
    got.add subs[0]
  assert got == @["Berlin", "Bremen"], $got
  assert (Query ^flt(rx"^B").keys) == @["Berlin"]
  assert (Query ^flt(rx"^B").count) == 2

  # filter on an inner level (an explicit "" walks the children of ^flt2("c1"))
  got.setLen(0)
  for city in OrderItr ^flt2("c1", "", rx"^B"):
    got.add city
  assert got == @["Berlin", "Bremen"], $got

proc autoChildren() =
  # a literal subscript that addresses a node iterates its children
  Kill: ^ac
  Set:
    ^ac("c1", "B") = "1"
    ^ac("c1", "C") = "1"
    ^ac("c2", "B") = "1"

  var got: seq[string]
  for k in OrderItr ^ac("c1"):
    got.add k
  assert got == @["B", "C"], $got

  got.setLen(0)
  for k in OrderItr ^ac("c1").reverse:
    got.add k
  assert got == @["C", "B"], $got

  got.setLen(0)
  for subs in OrderItr ^ac("c1").keys:
    got.add subs[1]
  assert got == @["B", "C"], $got
  for c in OrderItr ^ac("c1").count:
    assert c == 2

  # a literal that does not address a node stays the start point
  got.setLen(0)
  for k in OrderItr ^ac:
    got.add k
  assert got == @["c1", "c2"], $got

  got.setLen(0)
  for k in OrderItr ^ac("c1x"):
    got.add k
  assert got == @["c2"], $got

if isMainModule:
    test "setup": setup()
    test "stringAndSequence": stringAndSequence()
    test "setNextPrev": setNextPrevTest()
    test "readnext": readnext()
    test "ranges": ranges()
    test "filters": filters()
    test "autoChildren": autoChildren()