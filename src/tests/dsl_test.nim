import std/[unittest]
import yottadb

# Systematic Query/Order coverage (expression forms). The iterator forms are
# covered in `dsliterators.nim`; local traversal in `nextnode.nim`.

const
  ALL_KEYS = @[
    "^LL(HAUS)",
    "^LL(HAUS,ELEKTRIK)",
    "^LL(HAUS,ELEKTRIK,DOSEN)",
    "^LL(HAUS,ELEKTRIK,DOSEN,1)",
    "^LL(HAUS,ELEKTRIK,DOSEN,2)",
    "^LL(HAUS,ELEKTRIK,DOSEN,3)",
    "^LL(HAUS,ELEKTRIK,DOSEN,4)",
    "^LL(HAUS,ELEKTRIK,KABEL)",
    "^LL(HAUS,ELEKTRIK,KABEL,FARBEN)",
    "^LL(HAUS,ELEKTRIK,KABEL,FIN)",
    "^LL(HAUS,ELEKTRIK,KABEL,STAERKEN)",
    "^LL(HAUS,ELEKTRIK,SICHERUNGEN)",
    "^LL(HAUS,FLAECHEN,RAUM1)",
    "^LL(HAUS,FLAECHEN,RAUM2)",
    "^LL(HAUS,HEIZUNG)",
    "^LL(HAUS,HEIZUNG,MESSGERAETE)",
    "^LL(HAUS,HEIZUNG,ROHRE)",
    "^LL(LAND)",
    "^LL(LAND,FLAECHEN)",
    "^LL(LAND,NUTZUNG)",
    "^LL(ORT)"]
  ALL_KEYS_REV = @[
    "^LL(ORT)",
    "^LL(LAND,NUTZUNG)",
    "^LL(LAND,FLAECHEN)",
    "^LL(LAND)",
    "^LL(HAUS,HEIZUNG,ROHRE)",
    "^LL(HAUS,HEIZUNG,MESSGERAETE)",
    "^LL(HAUS,HEIZUNG)",
    "^LL(HAUS,FLAECHEN,RAUM2)",
    "^LL(HAUS,FLAECHEN,RAUM1)",
    "^LL(HAUS,ELEKTRIK,SICHERUNGEN)",
    "^LL(HAUS,ELEKTRIK,KABEL,STAERKEN)",
    "^LL(HAUS,ELEKTRIK,KABEL,FIN)",
    "^LL(HAUS,ELEKTRIK,KABEL,FARBEN)",
    "^LL(HAUS,ELEKTRIK,KABEL)",
    "^LL(HAUS,ELEKTRIK,DOSEN,4)",
    "^LL(HAUS,ELEKTRIK,DOSEN,3)",
    "^LL(HAUS,ELEKTRIK,DOSEN,2)",
    "^LL(HAUS,ELEKTRIK,DOSEN,1)",
    "^LL(HAUS,ELEKTRIK,DOSEN)",
    "^LL(HAUS,ELEKTRIK)",
    "^LL(HAUS)"]

proc setupLL() =
  Kill: ^LL
  Set:
    ^LL("HAUS") = ""
    ^LL("HAUS", "ELEKTRIK") = ""
    ^LL("HAUS", "ELEKTRIK", "DOSEN") = ""
    ^LL("HAUS", "ELEKTRIK", "DOSEN", "1") = "Telefondose"
    ^LL("HAUS", "ELEKTRIK", "DOSEN", "2") = "Steckdose"
    ^LL("HAUS", "ELEKTRIK", "DOSEN", "3") = "IP-Dose"
    ^LL("HAUS", "ELEKTRIK", "DOSEN", "4") = "KFZ-Dose"
    ^LL("HAUS", "ELEKTRIK", "KABEL") = ""
    ^LL("HAUS", "ELEKTRIK", "KABEL", "FARBEN") = ""
    ^LL("HAUS", "ELEKTRIK", "KABEL", "FIN") = ""
    ^LL("HAUS", "ELEKTRIK", "KABEL", "STAERKEN") = ""
    ^LL("HAUS", "ELEKTRIK", "SICHERUNGEN") = ""
    ^LL("HAUS", "FLAECHEN", "RAUM1") = ""
    ^LL("HAUS", "FLAECHEN", "RAUM2") = ""
    ^LL("HAUS", "HEIZUNG") = ""
    ^LL("HAUS", "HEIZUNG", "MESSGERAETE") = ""
    ^LL("HAUS", "HEIZUNG", "ROHRE") = ""
    ^LL("LAND") = ""
    ^LL("LAND", "FLAECHEN") = ""
    ^LL("LAND", "NUTZUNG") = ""
    ^LL("ORT") = ""

# ------------ Test procs ------------

proc testQueryForward() =
  # full forward traversal, chaining through the returned key
  var collected: seq[string]
  var node = Query ^LL
  assert node == ALL_KEYS[0]
  while node.len > 0:
    collected.add node
    node = Query @node
  assert collected == ALL_KEYS

  # start after a key given as seq[string]
  var first = Query ^LL
  var nodeseq = Query @first.keys
  assert nodeseq == @["HAUS", "ELEKTRIK"]
  assert (Query ^LL(nodeseq)) == ALL_KEYS[2]

  # different starting points
  assert (Query ^LL("HAUS")) == ALL_KEYS[1]
  assert (Query ^LL("HAUS", "ELEKTRIK")) == ALL_KEYS[2]
  assert (Query ^LL()) == ALL_KEYS[0]
  assert (Query ^LL("ORT")) == ""          # last node
  assert (Query ^LL("zzz")) == ""          # nothing follows


proc testQueryPostfixes() =
  assert (Query ^LL.keys) == @["HAUS"]
  assert (Query ^LL("HAUS", "ELEKTRIK", "DOSEN", "1").keys) ==
         @["HAUS", "ELEKTRIK", "DOSEN", "2"]
  assert (Query ^LL("HAUS", "ELEKTRIK", "DOSEN", "1").val) == "Steckdose"
  assert (Query ^LL("HAUS", "ELEKTRIK", "DOSEN", "1").kv) ==
         ("^LL(HAUS,ELEKTRIK,DOSEN,2)", "Steckdose")
  assert (Query ^LL.count) == ALL_KEYS.len
  assert (Query ^LL.reverse.count) == ALL_KEYS.len
  assert (Query ^LL("ORT").keys) == @[]
  assert (Query ^LL("zzz").keys) == @[]
  assert (Query ^LL("ORT").val) == ""
  assert (Query ^LL("ORT").kv) == ("", "")


proc testQueryReverse() =
  var collected: seq[string]
  var node = Query ^LL.reverse
  assert node == ALL_KEYS_REV[0]
  while node.len > 0:
    collected.add node
    node = Query @node.reverse
  assert collected == ALL_KEYS_REV

  assert (Query ^LL("HAUS", "ELEKTRIK").reverse) == "^LL(HAUS)"
  assert (Query ^LL("HAUS", "ELEKTRIK", "DOSEN", "2").reverse) ==
         "^LL(HAUS,ELEKTRIK,DOSEN,1)"
  assert (Query ^LL("HAUS", "ELEKTRIK", "DOSEN", "2").val.reverse) == "Telefondose"
  assert (Query ^LL("HAUS", "ELEKTRIK", "DOSEN", "2").kv.reverse) ==
         ("^LL(HAUS,ELEKTRIK,DOSEN,1)", "Telefondose")
  assert (Query ^LL("HAUS").reverse) == ""     # nothing before the first node


proc testOrderForward() =
  # plain subscripts at the root level
  var subs: seq[string]
  var s = Order ^LL
  while s.len > 0:
    subs.add s
    s = Order ^LL(s)
  assert subs == @["HAUS", "LAND", "ORT"]

  # the same walk using .key and indirection
  var key = Order ^LL.key
  assert key == "^LL(HAUS)"
  key = Order @key.key
  assert key == "^LL(LAND)"
  key = Order @key.key
  assert key == "^LL(ORT)"

  # children of a node (trailing empty subscript)
  assert (Order ^LL("HAUS", "")) == "ELEKTRIK"
  assert (Order ^LL("HAUS", "ELEKTRIK")) == "FLAECHEN"
  assert (Order ^LL("HAUS", "HEIZUNG")) == ""
  assert (Order ^LL("HAUS", "ELEKTRIK", "DOSEN", "")) == "1"

  # postfixes
  assert (Order ^LL.count) == 3
  assert (Order ^LL("HAUS", "").keys) == @["HAUS", "ELEKTRIK"]
  assert (Order ^LL("HAUS", "").count) == 3
  assert (Order ^LL("HAUS", "").key) == "^LL(HAUS,ELEKTRIK)"
  assert (Order ^LL("HAUS", "").val) == ""
  assert (Order ^LL("HAUS", "").kv) == ("ELEKTRIK", "")
  assert (Order ^LL("HAUS", "ELEKTRIK", "DOSEN", "").keys) ==
         @["HAUS", "ELEKTRIK", "DOSEN", "1"]
  assert (Order ^LL("HAUS", "ELEKTRIK", "DOSEN", "").val) == "Telefondose"
  assert (Order ^LL("HAUS", "ELEKTRIK", "DOSEN", "").kv) == ("1", "Telefondose")
  assert (Order ^LL("HAUS", "ELEKTRIK", "DOSEN", "").count) == 4


proc testOrderReverse() =
  var subs: seq[string]
  var s = Order ^LL.reverse
  while s.len > 0:
    subs.add s
    s = Order ^LL(s).reverse
  assert subs == @["ORT", "LAND", "HAUS"]

  assert (Order ^LL("HAUS", "").reverse) == "HEIZUNG"
  assert (Order ^LL("HAUS", "HEIZUNG").reverse) == "FLAECHEN"
  assert (Order ^LL("HAUS", "ELEKTRIK", "DOSEN", "").reverse) == "4"
  assert (Order ^LL("HAUS", "ELEKTRIK", "DOSEN", "").key.reverse) ==
         "^LL(HAUS,ELEKTRIK,DOSEN,4)"
  assert (Order ^LL("HAUS", "").keys.reverse) == @["HAUS", "HEIZUNG"]
  assert (Order ^LL().keys.reverse) == @["ORT"]


proc testOrderIndirection() =
  # empty trailing subscript and indirection keys, forward and reverse
  assert (Order @"^LL(HAUS,ELEKTRIK,DOSEN,1)") == "2"
  assert (Order @"^LL(HAUS,ELEKTRIK,DOSEN,2)".keys) ==
         @["HAUS", "ELEKTRIK", "DOSEN", "3"]
  assert (Order @"^LL(HAUS,ELEKTRIK,DOSEN,2)".reverse) == "1"
  assert (Order @"^LL(HAUS,ELEKTRIK,DOSEN,2)".key.reverse) ==
         "^LL(HAUS,ELEKTRIK,DOSEN,1)"
  assert (Order @"^LL(HAUS,ELEKTRIK,DOSEN,1)".reverse) == ""
  assert (Order @"^LL(HAUS,ELEKTRIK,)".reverse.key) ==
         "^LL(HAUS,ELEKTRIK,SICHERUNGEN)"
  assert (Order @"^LL(HAUS,ELEKTRIK,SICHERUNGEN)".reverse.key) ==
         "^LL(HAUS,ELEKTRIK,KABEL)"
  assert (Order @"^LL(HAUS,ELEKTRIK,KABEL)".reverse.key) ==
         "^LL(HAUS,ELEKTRIK,DOSEN)"


proc testOrderEdgeCases() =
  assert (Query ^LL().keys) == @["HAUS"]
  assert (Order ^LL().keys) == @["HAUS"]
  assert (Order ^LL("HAUS", "zzz").keys.reverse) == @["HAUS", "HEIZUNG"]
  assert (Order ^LL("zzz").keys.reverse) == @["ORT"]
  assert (Order ^NOTEXIST) == ""
  assert (Order ^NOTEXIST.count) == 0
  assert (Order ^NOTEXIST.keys) == @[]


when isMainModule:
  setupLL()
  test "Query forward": testQueryForward()
  test "Query postfixes": testQueryPostfixes()
  test "Query reverse": testQueryReverse()
  test "Order forward": testOrderForward()
  test "Order reverse": testOrderReverse()
  test "Order indirection": testOrderIndirection()
  test "Order edge cases": testOrderEdgeCases()
