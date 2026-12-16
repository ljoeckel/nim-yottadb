import std/unittest
import std/strutils
import yottadb

type
  Address* = object of RootObj
    street*: string
    zip*: uint
    city*: string
    state*: string

  Customer* = object of RootObj
    id: int
    name: string
    first_name: string
    dob: int
    addresses: seq[Address]
    keywords: seq[string]


  Gender = enum
    male, female
  Relation = enum
    biological, step
  Responder = object
    id: int
    name: string
    gender: Gender
    occupation: string
    age: int
    siblings: seq[Sibling]
  Sibling = object
    sex: Gender
    birthYear: int
    relation: Relation
    alive: bool

  Place = object
    street: string
    zip: int
  Person = object
    id: int
    home: Place
    work: Place
    prev: seq[Place]

  Contact = object
    id: string
    name {.INDEX: "id".}: string
    emails {.INDEX: "id".}: seq[string]
    initial: char
    tags: seq[string]
    flags: set[char]
    scores: seq[int]

  PoiRec = object
    id {.ID.}: int
    poi_name {.INDEX: "id".}: string

  CityRef = object
    id {.ID.}: string
    name: string
    pois {.REF.}: seq[PoiRec]

  TownRef = object
    id {.ID.}: string
    pois {.REF, INDEX: "id".}: seq[PoiRec]

  CitySingleRef = object
    id {.ID.}: string
    name: string
    poi {.REF.}: PoiRec

  TownSingleRef = object
    id {.ID.}: string
    poi {.REF, INDEX: "id".}: PoiRec

  LazyCity = object
    id {.ID.}: string
    name: string
    poi {.REF, LAZY.}: PoiRec
    pois {.REF, LAZY.}: seq[PoiRec]


proc createData(kb: int): string =
  # create a binary string
  var binval: string
  for i in 0 .. 255:
    binval.add(i.char)
  repeat(binval, kb*4)


proc newCustomer(id: int): Customer =
  result =
    Customer(id: id, name:"Jöckel", first_name:"Lothar", dob:211299, keywords: @["Besteller", "Versender"],
      addresses: @[
        Address(street: "Bachstrasse 14", zip:6033, city:"Buchs", state:"AG"),
        Address(street: "Gartenweg 5", zip:6233, city:"Büron", state:"LU")
      ],
    )


proc testCompositionSerialization() =
  let customer = newCustomer(4711)
  saveObject(@[$customer.id], customer)

  let customer2 = loadObject[Customer](@["4711"])
  assert customer2 == customer

  # Add new attribute in db to simulation class change
  Set: ^Customer("4711", "Employment") = "TheCompany"
  let customer3 = loadObject[Customer](@["4711"])
  # should work, but no "Employment" attribute because we have old type definition
  assert customer3 == customer

  # Remvoe attribute in db to simulation class change
  Killnode: ^Customer("4711", "name")
  let customer4 = loadObject[Customer](@["4711"])
  assert customer4.name == ""
  assert customer4.id == 4711


proc testMultipleNestedTypes() =
  ## Two fields of the same type - and a nested object next to a top level
  ## record of that type - must not share storage.
  Kill: ^Person
  Kill: ^Place
  var p = Person(id: 1,
                 home: Place(street: "Home 1", zip: 1111),
                 work: Place(street: "Work 9", zip: 9999),
                 prev: @[Place(street: "Old 1", zip: 1),
                         Place(street: "Old 2", zip: 2)])
  saveObject(p.id, p)
  # a top level record of the nested type with the same id
  saveObject(1, Place(street: "Top", zip: 42))

  let p2 = loadObject[Person](@["1"])
  assert p2.home == Place(street: "Home 1", zip: 1111), $p2.home
  assert p2.work == Place(street: "Work 9", zip: 9999), $p2.work
  assert p2.prev == p.prev, $p2.prev
  assert loadObject[Place](@["1"]) == Place(street: "Top", zip: 42)

  # everything is stored inline: one tree per record, no ^Place nodes
  assert 0 == Data ^Place("1", "home", "street")
  assert 1 == Data ^Person("1", "home", "street")
  assert 1 == Data ^Person("1", "work", "street")
  assert 1 == Data ^Person("1", "prev", 0, "street")

  # shrinking the seq removes the stale element subtree
  p.prev = @[Place(street: "Only", zip: 7)]
  saveObject(p.id, p)
  assert loadObject[Person](@["1"]).prev == p.prev
  deleteObject[Person](@["1"])
  assert 0 == Data ^Person("1")
  # deleting the record leaves the top level record alone
  assert loadObject[Place](@["1"]).street == "Top"


proc testSeqShrink() =
  ## A shorter seq/set must not leave the old elements behind.
  Kill: ^Contact
  Kill: ^%ContactNAME
  Kill: ^%ContactEMAILS
  var c = Contact(id: "1", name: "Bob", emails: @["bob@x", "b@y"],
                  tags: @["a", "b", "c"], flags: {'a', 'b', 'c'},
                  scores: @[10, 20, 30])
  saveObject(@[c.id], c)
  assert c == loadObject[Contact](@["1"])

  c.tags = @["x"]
  c.emails = @["only@x"]
  c.flags = {'z'}
  c.scores = @[42]
  saveObject(@[c.id], c)

  let c2 = loadObject[Contact](@["1"])
  assert c2.tags == @["x"], $c2.tags
  assert c2.emails == @["only@x"], $c2.emails
  assert c2.flags == {'z'}, $c2.flags
  assert c2.scores == @[42], $c2.scores
  assert c2 == c

  # an empty seq removes its whole subtree
  c.tags = @[]
  c.flags = {}
  saveObject(@[c.id], c)
  let c3 = loadObject[Contact](@["1"])
  assert c3.tags.len == 0, $c3.tags
  assert c3.flags.len == 0, $c3.flags


proc testCharEmpty() =
  ## A char with no node value must stay at its default instead of raising.
  Kill: ^Contact
  Kill: ^%ContactNAME
  Kill: ^%ContactEMAILS
  var c = Contact(id: "2", name: "Ann", initial: 'Z')
  saveObject(@[c.id], c)
  assert loadObject[Contact](@["2"]).initial == 'Z'

  Killnode: ^Contact("2", "initial")
  let c2 = loadObject[Contact](@["2"])
  assert c2.initial == '\0'
  assert c2.name == "Ann"


proc testIndexMaintenance() =
  ## Index entries follow updates and deletes of the indexed fields.
  Kill: ^Contact
  Kill: ^%ContactNAME
  Kill: ^%ContactEMAILS
  var c = Contact(id: "7", name: "Bob")
  saveObject(@[c.id], c)
  assert 1 == Data ^%ContactNAME("Bob", "7")

  # renaming the object removes the old index entry
  c.name = "Robert"
  saveObject(@[c.id], c)
  assert 0 == Data ^%ContactNAME("Bob", "7")
  assert 1 == Data ^%ContactNAME("Robert", "7")

  # commas are valid in an indexed value (no more key/value splitting)
  c.name = "Robert, Jr."
  saveObject(@[c.id], c)
  assert 0 == Data ^%ContactNAME("Robert", "7")
  assert 1 == Data ^%ContactNAME("Robert, Jr.", "7")

  # seq fields are indexed per element
  c.emails = @["r@x", "r@y"]
  saveObject(@[c.id], c)
  assert 1 == Data ^%ContactEMAILS("r@x", "7")
  assert 1 == Data ^%ContactEMAILS("r@y", "7")
  c.emails = @["new@x"]
  saveObject(@[c.id], c)
  assert 0 == Data ^%ContactEMAILS("r@x", "7")
  assert 0 == Data ^%ContactEMAILS("r@y", "7")
  assert 1 == Data ^%ContactEMAILS("new@x", "7")

  # deleting the object clears its index entries
  deleteObject[Contact](@["7"])
  assert 0 == Data ^Contact("7")
  assert 0 == Data ^%ContactNAME("Robert, Jr.", "7")
  assert 0 == Data ^%ContactEMAILS("new@x", "7")


proc testIdAndRef() =
  ## `{.ID.}` derives the record key, `{.REF.}` stores only the ids and
  ## cascades the referenced records into their own global.
  Kill:
    ^PoiRec
    ^%PoiRecPOINAME
    ^CityRef
    ^TownRef
    ^%TownRefPOIS

  var city = CityRef(id: "C1", name: "Zug",
                     pois: @[PoiRec(id: 10, poi_name: "See"),
                             PoiRec(id: 11, poi_name: "Altstadt")])
  saveObject(city)                       # key comes from `id {.ID.}`

  # the POIs were saved in their own global
  assert 10 == Data ^PoiRec("10")
  assert 10 == Data ^PoiRec("11")
  assert "See" == Get ^PoiRec("10", "poi_name")
  assert 1 == Data ^%PoiRecPOINAME("See", "10")
  # the city only holds the ids
  assert 10 == Data ^CityRef("C1")
  assert "10" == Get ^CityRef("C1", "pois", 0)
  assert "11" == Get ^CityRef("C1", "pois", 1)
  assert 1 == Data ^CityRef("C1", "name")
  assert 0 == Data ^CityRef("C1", "pois", 0, "poi_name")

  # loading resolves the references
  let loaded = loadObject[CityRef](@["C1"])
  assert loaded == city

  # replacing the list drops the old ids, the POI records stay
  city.pois = @[PoiRec(id: 12, poi_name: "Zugersee")]
  saveObject(city)
  assert 1 == Data ^CityRef("C1", "pois", 0)
  assert 0 == Data ^CityRef("C1", "pois", 1)
  assert 10 == Data ^PoiRec("10")
  assert 10 == Data ^PoiRec("12")
  assert loadObject[CityRef](@["C1"]).pois == city.pois

  # a dangling reference raises on load
  deleteObject[PoiRec](12)
  expect YdbError:
    discard loadObject[CityRef](@["C1"])
  # ... but the owner can still be deleted
  deleteObject(city)
  assert 0 == Data ^CityRef("C1")

  # an index on a {.REF.} field indexes the ids without loading the records
  var town = TownRef(id: "T1",
                     pois: @[PoiRec(id: 20, poi_name: "Alpha"),
                             PoiRec(id: 21, poi_name: "Beta")])
  saveObject(town)
  assert 1 == Data ^%TownRefPOIS("20", "T1")
  assert 1 == Data ^%TownRefPOIS("21", "T1")
  town.pois = @[PoiRec(id: 21, poi_name: "Beta")]
  saveObject(town)
  assert 0 == Data ^%TownRefPOIS("20", "T1")
  assert 1 == Data ^%TownRefPOIS("21", "T1")
  deleteObject(town)
  assert 0 == Data ^%TownRefPOIS("21", "T1")
  assert 10 == Data ^PoiRec("21")       # referenced record is not deleted


proc testSingleRef() =
  ## A single object field marked `{.REF.}` stores only its id and cascades
  ## the referenced record, just like a `{.REF.}` seq.
  Kill:
    ^CitySingleRef
    ^TownSingleRef
    ^%TownSingleRefPOI
    ^PoiRec
    ^%PoiRecPOINAME

  var city = CitySingleRef(id: "S1", name: "Zug",
                           poi: PoiRec(id: 30, poi_name: "See"))
  saveObject(city)
  # the referenced record lives in its own global, the owner stores only its id
  assert 10 == Data ^PoiRec("30")
  assert "See" == Get ^PoiRec("30", "poi_name")
  assert "30" == Get ^CitySingleRef("S1", "poi")
  assert 0 == Data ^CitySingleRef("S1", "poi", "poi_name")
  assert loadObject[CitySingleRef](@["S1"]) == city

  # replacing the reference updates the id and cascades the new record
  city.poi = PoiRec(id: 31, poi_name: "Altstadt")
  saveObject(city)
  assert "31" == Get ^CitySingleRef("S1", "poi")
  assert 10 == Data ^PoiRec("31")
  assert 10 == Data ^PoiRec("30")        # old referenced record is kept
  assert loadObject[CitySingleRef](@["S1"]).poi.poi_name == "Altstadt"

  # a dangling single reference raises on load
  deleteObject[PoiRec](31)
  expect YdbError:
    discard loadObject[CitySingleRef](@["S1"])
  deleteObject(city)
  assert 0 == Data ^CitySingleRef("S1")
  assert 10 == Data ^PoiRec("30")        # owner delete keeps referenced record

  # an index on a single `{.REF.}` field indexes the id without loading
  var town = TownSingleRef(id: "T1", poi: PoiRec(id: 41, poi_name: "Alpha"))
  saveObject(town)
  assert 1 == Data ^%TownSingleRefPOI("41", "T1")
  town.poi = PoiRec(id: 42, poi_name: "Beta")
  saveObject(town)
  assert 0 == Data ^%TownSingleRefPOI("41", "T1")
  assert 1 == Data ^%TownSingleRefPOI("42", "T1")
  deleteObject(town)
  assert 0 == Data ^%TownSingleRefPOI("42", "T1")

proc testLazyRef() =
  ## `{.REF, LAZY.}` fields are skipped by default (`lazy = true`) and loaded
  ## when the caller requests an eager load (`lazy = false`).
  Kill:
    ^LazyCity
    ^%LazyCityPOI
    ^%LazyCityPOIS
    ^PoiRec
    ^%PoiRecPOINAME

  var city = LazyCity(id: "L1", name: "Zug",
                      poi: PoiRec(id: 50, poi_name: "See"),
                      pois: @[PoiRec(id: 51, poi_name: "Altstadt")])
  saveObject(city)
  assert 10 == Data ^PoiRec("50")
  assert 10 == Data ^PoiRec("51")
  assert "50" == Get ^LazyCity("L1", "poi")

  # default lazy load does not resolve the lazy references
  let loaded = loadObject[LazyCity](@["L1"])
  assert loaded.id == "L1" and loaded.name == "Zug"
  assert loaded.poi.id == 0 and loaded.pois.len == 0

  # eager load resolves them
  let eager = loadObject[LazyCity](@["L1"], lazy = false)
  assert eager.poi.id == 50 and eager.poi.poi_name == "See"
  assert eager.pois.len == 1
  assert eager.pois[0].id == 51
  assert eager.pois[0].poi_name == "Altstadt"

  # the flag also works together with a custom global name
  saveObject(city, "^LazyCities")
  let customLazy = loadObject[LazyCity](@["L1"], "^LazyCities")
  assert customLazy.poi.id == 0
  let custom = loadObject[LazyCity](@["L1"], "^LazyCities", lazy = false)
  assert custom.poi.id == 50

  # a missing referenced record only fails on an eager load
  deleteObject[PoiRec](50)
  let afterDelete = loadObject[LazyCity](@["L1"])
  assert afterDelete.poi.id == 0
  expect YdbError:
    discard loadObject[LazyCity](@["L1"], lazy = false)

when isMainModule:
  suite "Object Serialization Tests":
    test "composition serialization": testCompositionSerialization()
    test "multiple nested types": testMultipleNestedTypes()
    test "seq/set shrink on re-save": testSeqShrink()
    test "char field with a missing node": testCharEmpty()
    test "index maintenance": testIndexMaintenance()
    test "id and ref": testIdAndRef()
    test "single ref": testSingleRef()
    test "lazy ref": testLazyRef()
