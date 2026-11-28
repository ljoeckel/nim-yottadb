import std/[strformat, strutils, unittest]
import yottadb

# Systematic coverage for the `ydb:` block and value operations on reads.
# Plain Set/Get is covered in `setget.nim`, Query/Order in `dsl_test.nim`.

proc testYdbBlock() =
  Kill: ^YDB
  ydb:
    ^YDB = "root"
    ^YDB(1, "name") = "Lothar"
    ^YDB(1, "count") = 1
  assert "root" == Get ^YDB

  ydb:
    let name = ^YDB(1, "name")
    let count = ^YDB(1, "count").int
    let combined = ^YDB(1, "name") & "," & ^YDB(1, "count")
    assert name == "Lothar"
    assert count == 1
    assert combined == "Lothar,1"

  # the block does not introduce a scope
  ydb:
    let visible = ^YDB(1, "name")
  assert visible == "Lothar"

  # reads in command position and in arithmetic
  ydb:
    assert ^YDB(1, "name") == "Lothar"
    assert ^YDB(1, "count").int == 1
    assert ^YDB(1, "count").int + 41 == 42

  # writes whose value is computed from a read
  ydb:
    ^YDB(2, "copy") = ^YDB(1, "name")
    ^YDB(2, "expr") = ^YDB(1, "count").int + 1
  assert "Lothar" == Get ^YDB(2, "copy")
  assert "2" == Get ^YDB(2, "expr")

  # postfix conversions on block reads
  ydb:
    assert ^YDB(1, "count").float == 1.0

  # a missing global reads as an empty string
  ydb:
    assert ^YDB(999, "missing") == ""


proc testYdbIndirection() =
  var key = "^YDBI(1, name)"
  ydb:
    @key = "Arno"
    assert @key == "Arno"
  assert "Arno" == Get ^YDBI(1, "name")

  key = "^YDBI(1, adress)"
  ydb:
    @key = "CH-44053"
    assert @key == "CH-44053"
  assert "CH-44053" == Get ^YDBI(1, "adress")

  # name without embedded subscripts, extended in the block
  var gbl = "^YDBI2"
  ydb:
    @gbl(1) = 1
    assert @gbl(1).int == 1
  assert "1" == Get ^YDBI2(1)

  # @[..] as a subscript sequence
  let id = "42"
  ydb:
    @gbl(@["A", id]) = "seq"
  assert "seq" == Get ^YDBI2("A", "42")


proc setCustomerName(id: int, name: string) =
  ydb:
    let key = &"^YDBP({id}, name)"
    @key = name

proc testYdbInProc() =
  Kill: ^YDBP
  setCustomerName(4711, "Lothar")
  assert "Lothar" == Get ^YDBP(4711, "name")
  setCustomerName(4712, "Martina")
  assert "Martina" == Get ^YDBP(4712, "name")


proc testYdbMixed() =
  Kill: ^YDBM
  ydb:
    ^YDBM(1) = "one"
    ^YDBM(2) = "two"
  assert 2 == (Query ^YDBM.count)

  # classic DSL macros are left untouched inside the block
  ydb:
    assert Data(^YDBM(1)) == 1
    assert (Increment ^YDBM("cnt")) == 1

  Killnode: ^YDBM(2)
  ydb:
    ^YDBM(3) = ^YDBM(1) & "+" & ^YDBM(2)
    assert ^YDBM(3) == "one+"
  assert "one+" == Get ^YDBM(3)








proc testValueOps() =
  # `.len`, `.toUpperAscii`, ... are regular proc calls on the fetched value,
  # not DSL postfixes. Only known postfixes (`.int`, `.seqInt`, ...) are
  # interpreted by the DSL.
  Kill: ^VOP
  Set: ^VOP("s") = "hello"

  assert (Get ^VOP("s").len) == 5
  assert (Get ^VOP("s")).len == 5
  assert (Get ^VOP("s").toUpperAscii) == "HELLO"
  assert (Get ^VOP("s")[0..2]) == "hel"
  assert (Get ^VOP("s").split('l').len) == 3

  ydb:
    assert ^VOP("s").len == 5
    let n = ^VOP("s").len
    assert n == 5
    assert ^VOP("s").toUpperAscii == "HELLO"
    assert ^VOP("s")[0..2] == "hel"
    assert ^VOP("s").split('l').len == 3

  # a known postfix stays inside the read, a following op applies to the value
  Set: ^VOP("seq") = @[1, 2, 3]
  assert (Get ^VOP("seq").seqInt).len == 3
  assert (Get ^VOP("seq").seqInt)[1] == 2
  ydb:
    assert ^VOP("seq").seqInt.len == 3
    assert ^VOP("seq").seqInt[1] == 2

  # value ops after an indirection read
  let key = "^VOP(s)"
  assert (Get @key).len == 5
  assert (Get @key.toUpperAscii) == "HELLO"
  assert (Get @key[0..2]) == "hel"
  ydb:
    assert @key.len == 5
    assert @key.toUpperAscii == "HELLO"
    assert @key[0..2] == "hel"


if isMainModule:
  test "ydb block": testYdbBlock()
  test "ydb indirection": testYdbIndirection()
  test "ydb in proc": testYdbInProc()
  test "ydb mixed": testYdbMixed()
  test "value ops": testValueOps()