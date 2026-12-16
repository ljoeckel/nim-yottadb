import std/[unittest, strutils, algorithm, options, sequtils, math]
import yottadb

# Tests for the SQL-like query layer (`ydbsql`).
#   * typed builder:   select(T).where(...).orderBy(...)
#   * text form:       sql(T, "WHERE ... ORDER BY ... LIMIT n")
#   * index usage:     the `{.INDEX.}` pragma on `Person`/`City` fields

type
  Person = object
    id: int
    name {.INDEX: "id".}: string
    city {.INDEX: "id".}: string
    age: int
    tags {.INDEX: "id".}: seq[string]

const PEOPLE = [
  (1, "Alice", "Bern", 30, @["a", "x"]),
  (2, "Bob", "Bern", 42, @["b"]),
  (3, "Carol", "Zug", 27, @["c", "x"]),
  (4, "Dave", "Zug", 55, @["d"]),
  (5, "Eve", "Basel", 42, @["e"]),
  (6, "Frank", "Basel", 19, @["f", "x"]),
  (7, "Grace", "Bern", 61, @["g"]),
]

proc newPerson(p: (int, string, string, int, seq[string])): Person =
  Person(id: p[0], name: p[1], city: p[2], age: p[3], tags: p[4])

proc setup() =
  Kill: ^Person
  Kill: ^%PersonNAME
  Kill: ^%PersonCITY
  Kill: ^%PersonTAGS
  for p in PEOPLE:
    let person = newPerson(p)
    saveObject(person.id, person)

proc names(rows: seq[Person]): seq[string] =
  rows.mapIt(it.name)

proc testScan() =
  setup()
  let rows = select(Person).all
  assert rows.len == PEOPLE.len
  assert rows.mapIt(it.id).sorted == @[1, 2, 3, 4, 5, 6, 7]

  assert select(Person).count == PEOPLE.len
  assert select(Person).limit(2).all.len == 2
  assert select(Person).offset(5).all.len == 2
  assert select(Person).offset(5).limit(1).all[0].id == 6

proc testWhereScan() =
  setup()
  # `age` and `id` are not indexed (no pragma) -> filtered scan
  assert select(Person).where(age > 40).all.names.sorted == @["Bob", "Dave", "Eve", "Grace"]
  assert select(Person).where(age >= 42).count == 4
  assert select(Person).where(age < 30).all.names.sorted == @["Carol", "Frank"]
  assert select(Person).where(age != 42).count == 5
  assert select(Person).where(age > 19 and age < 55).all.names.sorted == @["Alice", "Bob", "Carol", "Eve"]
  assert select(Person).where(city == "Bern" and age > 40).all.names.sorted == @["Bob", "Grace"]

proc testWhereIndex() =
  setup()
  # equality / prefix on an indexed field is answered by the index
  assert select(Person).where(city == "Zug").all.names.sorted == @["Carol", "Dave"]
  assert select(Person).where(name == "Bob").all[0].age == 42
  assert select(Person).where(name.startsWith("A")).all.names == @["Alice"]
  assert select(Person).where(name == "Nobody").all.len == 0

  # index on a seq field: every element is an entry
  assert select(Person).where(tags == "x").all.names.sorted == @["Alice", "Carol", "Frank"]
  # ... and a scan-based check on the same field
  assert select(Person).where(tags.contains("x")).count == 3

  # SQL IN and Nim-style membership
  assert select(Person).where(city in ["Bern", "Zug"]).count == 5
  assert select(Person).where(name in ["Alice", "Bob"]).all.names.sorted ==
         @["Alice", "Bob"]
  assert select(Person).where("x" in tags).all.names.sorted ==
         @["Alice", "Carol", "Frank"]
  assert select(Person).where("ice" in name).all.names == @["Alice"]
  assert select(Person).where(tags in ["x", "e"]).all.names.sorted ==
         @["Alice", "Carol", "Eve", "Frank"]
  assert select(Person).where(city notin ["Bern", "Zug"]).all.names.sorted ==
         @["Eve", "Frank"]
  assert select(Person).where("x" notin tags).all.names.sorted ==
         @["Bob", "Dave", "Eve", "Grace"]

  # BETWEEN (command syntax, call syntax and method syntax)
  assert select(Person).where(age between 30 and 45).all.names.sorted ==
         @["Alice", "Bob", "Eve"]
  assert select(Person).where(city == "Bern" and age between 30 and 50)
         .all.names.sorted == @["Alice", "Bob"]
  assert select(Person).where(between(age, 30, 45)).all.names.sorted ==
         @["Alice", "Bob", "Eve"]
  assert select(Person).where(age.between(30, 45)).all.names.sorted ==
         @["Alice", "Bob", "Eve"]

  # a where clause on a non-indexed field plus an index hit still filters
  assert select(Person).where(city == "Bern" and age > 40).all.names.sorted == @["Bob", "Grace"]

proc testLike() =
  setup()
  # LIKE with a literal prefix uses the index, everything else is a scan
  assert select(Person).where(name like "A%").all.names == @["Alice"]
  assert select(Person).where(name like "Alice").all.names == @["Alice"]
  assert select(Person).where(name like "Nobody%").count == 0
  assert select(Person).where(name like "%e").all.names.sorted ==
         @["Alice", "Dave", "Eve", "Grace"]
  assert select(Person).where(name like "%o%").all.names.sorted == @["Bob", "Carol"]
  assert select(Person).where(name like "_ob").all.names == @["Bob"]
  assert select(Person).where(name like "B%b").all.names == @["Bob"]
  assert select(Person).where(name like "%a%e").all.names.sorted == @["Dave", "Grace"]
  # `_` is exactly one character
  assert select(Person).where(name like "_rank").all.names == @["Frank"]
  assert select(Person).where(name like "__ank").all.names == @["Frank"]
  assert select(Person).where(name like "___ank").count == 0
  # a seq field matches when any element matches
  assert select(Person).where(tags like "%x%").all.names.sorted ==
         @["Alice", "Carol", "Frank"]
  # LIKE is case sensitive ("Alice" has no lowercase "a")
  assert select(Person).where(city == "Bern" and name like "%a%").all.names == @["Grace"]
  assert select(Person).where(name like "%A%").all.names == @["Alice"]

  # `like` combined with `and` - all the spellings that Nim's parser allows
  assert select(Person).where(city == "Bern" and name like "%a%").all.names == @["Grace"]
  assert select(Person).where(name like "%a%" and city == "Bern").all.names == @["Grace"]
  assert select(Person).where(name like "%a%" and city == "Bern" and age > 40).all.names == @["Grace"]
  assert select(Person).where((name like "%a%") and city == "Bern").all.names == @["Grace"]
  assert select(Person).where(like(name, "%a%") and city == "Bern").all.names == @["Grace"]

  # text form
  assert sql(Person, "WHERE name LIKE '%o%'").mapIt(it.name).sorted == @["Bob", "Carol"]
  assert sql(Person, "WHERE name LIKE 'C%' AND age < 30").mapIt(it.name) == @["Carol"]

proc testOr() =
  setup()
  # OR of two index hits (PEOPLE: Bern = Alice, Bob, Grace; Zug = Carol, Dave)
  assert select(Person).where(city == "Bern" or city == "Zug").all.names.sorted ==
         @["Alice", "Bob", "Carol", "Dave", "Grace"]
  assert select(Person).where(city == "Bern" or city == "Zug" or city == "Basel").count == 7
  # one alternative is not indexable -> scan, still correct
  assert select(Person).where(city == "Bern" or age > 50).all.names.sorted ==
         @["Alice", "Bob", "Dave", "Grace"]
  # `and` binds tighter than `or`
  assert select(Person).where(city == "Bern" and age > 35 or name == "Frank").all.names.sorted ==
         @["Bob", "Frank", "Grace"]
  # parentheses
  assert select(Person).where((city == "Bern" or city == "Zug") and age > 40).all.names.sorted ==
         @["Bob", "Dave", "Grace"]
  # chained `where` calls are AND-ed
  assert select(Person).where(city == "Bern" or city == "Zug").where(age > 40).all.names.sorted ==
         @["Bob", "Dave", "Grace"]
  # OR combined with `like`
  assert select(Person).where(name like "%a%" or city == "Basel").all.names.sorted ==
         @["Carol", "Dave", "Eve", "Frank", "Grace"]
  # the SQL spelling `field = value` (parsed as a named argument by Nim)
  assert select(Person).where(city == "Bern" or city = "Zug").count == 5
  assert select(Person).where(city = "Zug").count == 2
  assert select(Person).where(city = "Bern", age > 35).all.names.sorted == @["Bob", "Grace"]
  assert select(Person).where((city = "Bern") or (city = "Zug")).count == 5

  # text form
  assert sql(Person, "WHERE city = 'Bern' OR city = 'Zug'").mapIt(it.name).sorted ==
         @["Alice", "Bob", "Carol", "Dave", "Grace"]
  assert sql(Person, "WHERE city = 'Bern' OR city = 'Zug' AND age > 40").mapIt(it.name).sorted ==
         @["Alice", "Bob", "Dave", "Grace"]
  assert sql(Person, "WHERE (city = 'Bern' OR city = 'Zug') AND age > 40").mapIt(it.name).sorted ==
         @["Bob", "Dave", "Grace"]
  assert sql(Person, "WHERE (city = 'Bern' AND (age > 20 OR age < 10)) OR name = 'Frank'").mapIt(it.name).sorted ==
         @["Alice", "Bob", "Frank", "Grace"]

  # deleteAll through an OR
  assert select(Person).where(city == "Bern" or city == "Zug").deleteAll == 5
  assert select(Person).all.names.sorted == @["Eve", "Frank"]

proc testGroupBy() =
  setup()
  # PEOPLE: Bern Alice 30, Bob 42, Grace 61 | Basel Eve 42, Frank 19 | Zug Carol 27, Dave 55
  let byCity = select(Person).groupBy(city, n = count(), total = sum(age))
  assert byCity.len == 3
  assert byCity.mapIt(it.city) == @["Basel", "Bern", "Zug"]   # sorted by the key
  assert byCity[0].n == 2 and byCity[0].total == 61
  assert byCity[1].n == 3 and byCity[1].total == 133
  assert byCity[2].n == 2 and byCity[2].total == 82

  # an aggregate without an alias keeps the field name
  let totals = select(Person).groupBy(city, sum(age))
  assert totals[1].city == "Bern" and totals[1].age == 133

  # min / max / avg
  let stats = select(Person).groupBy(city, lo = min(age), hi = max(age), mean = avg(age))
  assert stats[2].lo == 27 and stats[2].hi == 55
  assert abs(stats[2].mean - 41.0) < 0.0001
  assert abs(stats[0].mean - 30.5) < 0.0001

  # the query's predicates, ordering and paging feed the aggregation
  let filtered = select(Person).where(age > 40).groupBy(city, n = count())
  assert filtered.mapIt(it.n).sum == 4    # Bob, Dave, Eve, Grace
  let limited = select(Person).orderBy(age).limit(3).groupBy(city, n = count())
  assert limited.mapIt(it.n).sum == 3

  # index served input (city is indexed)
  assert select(Person).where(city == "Bern").groupBy(city, total = sum(age))[0].total == 133

  # two group keys
  let byCityName = select(Person).groupBy(city, name, n = count())
  assert byCityName.len == 7
  assert byCityName[0].city == "Basel" and byCityName[0].name == "Eve"

  # without an aggregate: the distinct key values
  assert select(Person).groupBy(city).mapIt(it.city) == @["Basel", "Bern", "Zug"]

  # post-aggregation filter: `having` on the groupBy result sees the aliases
  let many = select(Person).groupBy(city, cnt = count()).having(cnt > 2)
  assert many.len == 1 and many[0].city == "Bern" and many[0].cnt == 3
  let chained = select(Person).groupBy(city, n = count()).having(n > 1).having(city != "Zug")
  assert chained.mapIt(it.city) == @["Basel", "Bern"]
  let single = select(Person).groupBy(city, n = count())
                       .having(n == 2 and city == "Basel")
  assert single.len == 1 and single[0].city == "Basel"

proc testOrderBy() =
  setup()
  # indexed field: the index walk is already ordered
  assert select(Person).orderBy(name).all.names ==
         @["Alice", "Bob", "Carol", "Dave", "Eve", "Frank", "Grace"]
  assert select(Person).orderByDesc(name).all.names ==
         @["Grace", "Frank", "Eve", "Dave", "Carol", "Bob", "Alice"]
  assert select(Person).orderBy(name).limit(3).all.names == @["Alice", "Bob", "Carol"]

  # numeric index field sorted numerically (9 < 10 < 11)
  assert select(Person).orderBy(id).all.mapIt(it.id) == @[1, 2, 3, 4, 5, 6, 7]

  # not indexed: in-memory sort
  assert select(Person).orderBy(age).all.mapIt(it.age).sorted == @[19, 27, 30, 42, 42, 55, 61]
  assert select(Person).orderBy(age).all[0].name == "Frank"
  assert select(Person).orderByDesc(age).all[0].name == "Grace"
  # secondary key
  let byAgeThenName = select(Person).orderBy(age).orderBy(name).all
  assert byAgeThenName[0].name == "Frank"
  assert byAgeThenName[^1].name == "Grace"

  # ordering combined with a filter
  assert select(Person).where(city == "Bern").orderByDesc(age).all.mapIt(it.age) == @[61, 42, 30]

proc testFirstAndItems() =
  setup()
  assert select(Person).where(name == "Carol").first.get.name == "Carol"
  assert select(Person).where(name == "Nobody").first.isNone
  assert select(Person).orderByDesc(name).first.get.name == "Grace"

  var seen: seq[string]
  for person in select(Person).where(city == "Basel").orderBy(name):
    seen.add person.name
  assert seen == @["Eve", "Frank"]

proc testDeleteAll() =
  setup()
  assert select(Person).where(city == "Zug").deleteAll == 2
  assert select(Person).count == 5
  assert select(Person).where(city == "Zug").count == 0
  # the index entries are gone as well
  assert 0 == Data ^%PersonNAME("Carol", "3")
  assert 0 == Data ^%PersonNAME("Dave", "4")
  assert 1 == Data ^%PersonNAME("Alice", "1")

  assert select(Person).where(age < 30).deleteAll == 1    # Frank
  assert select(Person).count == 4

proc testTextForm() =
  setup()
  assert sql(Person, "SELECT * FROM Person WHERE city = 'Bern'").mapIt(it.name).sorted ==
         @["Alice", "Bob", "Grace"]
  assert sql(Person, "WHERE age >= 42 ORDER BY age DESC").mapIt(it.age) == @[61, 55, 42, 42]
  assert sql(Person, "WHERE name LIKE 'A%'").mapIt(it.name) == @["Alice"]
  assert sql(Person, "WHERE name LIKE '%x%'").len == 0    # no field contains an "x"
  assert sql(Person, "WHERE tags LIKE '%x%'").mapIt(it.name).sorted ==
         @["Alice", "Carol", "Frank"]
  assert sql(Person, "WHERE age > 19 AND age < 55 ORDER BY name LIMIT 2").mapIt(it.name) ==
         @["Alice", "Bob"]
  assert sql(Person, "ORDER BY name DESC LIMIT 2 OFFSET 1").mapIt(it.name) ==
         @["Frank", "Eve"]
  assert sql(Person, "WHERE age <> 42").len == 5

proc testMultiSubscriptRecords() =
  # records saved with two subscripts: scan depth 2, index hit keeps the key
  type City = object
    name {.INDEX: "country".}: string
    country: string
    population: int

  Kill: ^City
  Kill: ^%CityNAME
  saveObject(@["CH", "Zug"], City(name: "Zug", country: "CH", population: 30000))
  saveObject(@["CH", "Bern"], City(name: "Bern", country: "CH", population: 130000))
  saveObject(@["DE", "Zug"], City(name: "Zug", country: "DE", population: 4000))

  # scan with keyDepth = 2
  assert select(City, keyDepth = 2).count == 3
  assert select(City, keyDepth = 2, prefix = @["CH"]).count == 2
  assert select(City, keyDepth = 2, prefix = @["CH"]).orderBy(name).all.mapIt(it.name) ==
         @["Bern", "Zug"]

  # index lookup returns both "Zug" records, with their full key
  let zugs = select(City, keyDepth = 2).where(name == "Zug").all
  assert zugs.len == 2
  assert zugs.mapIt(it.country).sorted == @["CH", "DE"]

  # ... and deleteAll removes exactly those records
  assert select(City, keyDepth = 2).where(name == "Zug").deleteAll == 2
  assert select(City, keyDepth = 2).count == 1
  Kill: ^City
  Kill: ^%CityNAME

# Nested field paths: `where(home.city == ...)`, `orderBy(home.city)`, ...

type
  Addr = object
    city: string
    zip: int
  Employee = object
    id: int
    name {.INDEX: "id".}: string
    home: Addr
    work: Addr

const EMPLOYEES = [
  (1, "Ann", ("Bern", 3000), ("Zug", 6300)),
  (2, "Ben", ("Zug", 6300), ("Bern", 3000)),
  (3, "Cid", ("Basel", 4000), ("Basel", 4000)),
]

proc setupEmployees() =
  Kill: ^Employee
  Kill: ^%EmployeeNAME
  for e in EMPLOYEES:
    saveObject(e[0], Employee(id: e[0], name: e[1],
                              home: Addr(city: e[2][0], zip: e[2][1]),
                              work: Addr(city: e[3][0], zip: e[3][1])))

proc testNestedFields() =
  setupEmployees()
  # `home` and `work` are separate sub-trees; a path must not mix them up
  assert select(Employee).where(home.city == "Zug").all.mapIt(it.name) == @["Ben"]
  assert select(Employee).where(work.city == "Zug").all.mapIt(it.name) == @["Ann"]

  # every operator works on a nested path, and nested paths are never indexed
  assert select(Employee).where(home.city.startsWith("B")).all.mapIt(it.name).sorted ==
         @["Ann", "Cid"]
  assert select(Employee).where(home.city like "%as%").all.mapIt(it.name) == @["Cid"]
  assert select(Employee).where(home.zip > 3500).all.mapIt(it.name).sorted ==
         @["Ben", "Cid"]

  # mixed with top level fields, `and` / `or`
  assert select(Employee).where(name != "Cid" and home.city == "Bern").all.mapIt(it.name) ==
         @["Ann"]
  assert select(Employee).where(home.city == "Zug" or work.city == "Basel").all.mapIt(it.name).sorted ==
         @["Ben", "Cid"]

  # ordering by a nested field
  assert select(Employee).orderBy(home.city).all.mapIt(it.home.city) ==
         @["Basel", "Bern", "Zug"]
  assert select(Employee).orderByDesc(home.zip).all.mapIt(it.home.zip) ==
         @[6300, 4000, 3000]

  # text form
  assert sql(Employee, "WHERE home.city = 'Zug'").mapIt(it.name) == @["Ben"]
  assert sql(Employee, "WHERE work.zip = 3000").mapIt(it.name) == @["Ben"]
  assert sql(Employee, "WHERE home.zip >= 3000 ORDER BY home.city DESC").mapIt(it.home.city) ==
         @["Zug", "Bern", "Basel"]
  Kill: ^Employee
  Kill: ^%EmployeeNAME

# Joins: `select(User).join(Order, id == customer_id)`
#
# `Sale.customer_id` is also the check that a field name with an underscore can
# be indexed: the index global is `^%SaleCUSTOMERID` (see `indexNamePart`).

type
  Customer = object
    id: int
    name: string
    city: string
  Sale = object
    saleId: int
    customer_id {.INDEX: "saleId".}: int
    item: string
  JoinPoi = object
    id {.ID.}: int
    name: string
  JoinCity = object
    id {.ID.}: string
    name: string
    poi {.REF.}: JoinPoi
  GeoCity = object
    id {.ID.}: string
    name {.INDEX: "id".}: string
    pos: GeoPoint
  TagPoi = object
    id {.ID.}: int
    category: seq[string]
  TagCity = object
    id {.ID.}: string
    name: string
    pois {.REF.}: seq[TagPoi]

const CUSTOMERS = [(1, "Ann", "Bern"), (2, "Ben", "Zug"),
                   (3, "Cid", "Basel"), (4, "Dee", "Bern")]
const SALES = [(10, 1, "Laptop"), (11, 1, "Case"), (12, 2, "Mouse"),
               (13, 3, "HDD 1TB"), (14, 3, "HDD 8TB"),
               (15, 99, "Ghost")]        # no customer 99

proc setupJoin() =
  assert indexGlobal[Sale]("customer_id") == "^%SaleCUSTOMERID"
  assert indexGlobal[Sale]("saleId") == "^%SaleSALEID"
  Kill: ^Customer
  Kill: ^Sale
  Kill: ^%SaleCUSTOMERID
  for c in CUSTOMERS:
    saveObject(c[0], Customer(id: c[0], name: c[1], city: c[2]))
  for s in SALES:
    saveObject(s[0], Sale(saleId: s[0], customer_id: s[1], item: s[2]))

proc testJoin() =
  setupJoin()
  # SELECT customer.name, sale.item FROM customer
  #   INNER JOIN sale ON customer.id = sale.customer_id
  var pairs: seq[string]
  for (c, s) in select(Customer).join(Sale, id == customer_id):
    pairs.add c.name & "/" & s.item
  assert pairs == @["Ann/Laptop", "Ann/Case", "Ben/Mouse",
                    "Cid/HDD 1TB", "Cid/HDD 8TB"]   # Dee has no sale

  # the condition may be written in either order, optionally qualified
  pairs = @[]
  for (c, s) in select(Customer).join(Sale, customer_id == id):
    pairs.add c.name & "/" & s.item
  assert pairs.len == 5
  pairs = @[]
  for (c, s) in select(Customer).join(Sale, Customer.id == Sale.customer_id):
    pairs.add c.name & "/" & s.item
  assert pairs.len == 5

  # filters on either side
  pairs = @[]
  for (c, s) in select(Customer).where(city == "Bern").join(Sale, id == customer_id):
    pairs.add c.name & "/" & s.item
  assert pairs == @["Ann/Laptop", "Ann/Case"]
  pairs = @[]
  for (c, s) in join(Customer, select(Sale).where(item like "HDD%"), id == customer_id):
    pairs.add c.name & "/" & s.item
  assert pairs == @["Cid/HDD 1TB", "Cid/HDD 8TB"]

  # the right side's order applies per left row
  pairs = @[]
  for (c, s) in join(Customer, select(Sale).orderByDesc(item), id == customer_id):
    pairs.add c.name & "/" & s.item
  assert pairs == @["Ann/Laptop", "Ann/Case", "Ben/Mouse",
                    "Cid/HDD 8TB", "Cid/HDD 1TB"]

  # result helpers
  assert select(Customer).join(Sale, id == customer_id).count == 5
  assert select(Customer).join(Sale, id == customer_id).all.len == 5
  let one = select(Customer).join(Sale, id == customer_id).first
  assert one.isSome and one.get()[0].name == "Ann" and one.get()[1].item == "Laptop"

  # the right join field has no index here -> one filtered scan per left row
  pairs = @[]
  for (s, c) in select(Sale).join(Customer, customer_id == id):
    pairs.add c.name & "/" & s.item
  assert pairs.len == 5 and pairs[0] == "Ann/Laptop"

  # LEFT JOIN: every customer, with `none` when there is no sale
  var leftRows: seq[string]
  for (c, s) in select(Customer).leftJoin(Sale, id == customer_id):
    leftRows.add c.name & "/" & (if s.isSome: s.get().item else: "-")
  assert leftRows == @["Ann/Laptop", "Ann/Case", "Ben/Mouse",
                       "Cid/HDD 1TB", "Cid/HDD 8TB", "Dee/-"]
  assert select(Customer).leftJoin(Sale, id == customer_id).count == 6
  assert select(Customer).leftJoin(Sale, id == customer_id).all.len == 6
  # a left row without a match is yielded once with `none`
  var noSale: seq[string]
  for (c, s) in select(Customer).where(city == "Bern").leftJoin(Sale, id == customer_id):
    if s.isNone: noSale.add c.name
  assert noSale == @["Dee"]

  # RIGHT JOIN: every sale, with `none` when no customer matches
  var rightRows: seq[string]
  for (c, s) in select(Customer).rightJoin(Sale, id == customer_id):
    rightRows.add (if c.isSome: c.get().name else: "?") & "/" & s.item
  assert rightRows == @["Ann/Laptop", "Ann/Case", "Ben/Mouse",
                        "Cid/HDD 1TB", "Cid/HDD 8TB", "?/Ghost"]
  assert select(Customer).rightJoin(Sale, id == customer_id).count == 6
  assert select(Customer).rightJoin(Sale, id == customer_id).all.len == 6
  # a filter on the left side does not drop right rows: they come back as `none`
  var zugRows: seq[string]
  for (c, s) in select(Customer).where(city == "Zug").rightJoin(Sale, id == customer_id):
    zugRows.add (if c.isSome: c.get().name else: "?") & "/" & s.item
  assert zugRows.len == 6 and zugRows.count("Ben/Mouse") == 1

  # FULL JOIN: both sides, with `none` where nothing matches
  var fullRows: seq[string]
  for (c, s) in select(Customer).fullJoin(Sale, id == customer_id):
    fullRows.add (if c.isSome: c.get().name else: "?") & "/" &
                 (if s.isSome: s.get().item else: "-")
  assert fullRows == @["Ann/Laptop", "Ann/Case", "Ben/Mouse", "Cid/HDD 1TB",
                       "Cid/HDD 8TB", "Dee/-", "?/Ghost"]
  assert select(Customer).fullJoin(Sale, id == customer_id).count == 7
  assert select(Customer).fullJoin(Sale, id == customer_id).all.len == 7
  # a left filter keeps the right rows (they become `none` on the left)
  assert select(Customer).where(city == "Zug")
           .fullJoin(Sale, id == customer_id).count == 6

  # a nested path (qualified, since both types have a `city` field)
  setupEmployees()
  pairs = @[]
  for (e, c) in select(Employee).join(Customer, Employee.home.city == Customer.city):
    pairs.add e.name & "/" & c.name
  assert pairs == @["Ann/Ann", "Ann/Dee", "Ben/Ben", "Cid/Cid"]
  Kill: ^Employee
  Kill: ^%EmployeeNAME
  Kill: ^Customer
  Kill: ^Sale
  Kill: ^%SaleCUSTOMERID

proc testJoinRef() =
  Kill:
    ^JoinCity
    ^JoinPoi
  saveObject(JoinCity(id: "C1", name: "Alpha", poi: JoinPoi(id: 10, name: "Ten")))
  saveObject(JoinCity(id: "C2", name: "Beta", poi: JoinPoi(id: 11, name: "Eleven")))

  # JoinCity.poi is a single {.REF.}: its join key is the stored id, and the
  # right side (JoinPoi.id) is an {.ID.} key -> direct record lookup.
  var pairs: seq[string]
  for (c, p) in select(JoinCity).join(JoinPoi, JoinCity.poi == JoinPoi.id):
    pairs.add c.name & "/" & p.name
  assert pairs == @["Alpha/Ten", "Beta/Eleven"]

  # arbitrary loop variable names work as qualifiers too
  pairs = @[]
  for (c, p) in select(JoinCity).join(JoinPoi, c.poi == p.id):
    pairs.add c.name & "/" & p.name
  assert pairs == @["Alpha/Ten", "Beta/Eleven"]

  # filters on either side still apply
  pairs = @[]
  for (c, p) in select(JoinCity).join(select(JoinPoi).where(name == "Ten"),
                                      JoinCity.poi == JoinPoi.id):
    pairs.add c.name & "/" & p.name
  assert pairs == @["Alpha/Ten"]
  pairs = @[]
  for (c, p) in select(JoinCity).where(name == "Beta")
                             .join(JoinPoi, JoinCity.poi == JoinPoi.id):
    pairs.add c.name & "/" & p.name
  assert pairs == @["Beta/Eleven"]
  Kill:
    ^JoinCity
    ^JoinPoi

proc testInQuery() =
  Kill:
    ^TagCity
    ^TagPoi
  saveObject(TagCity(id: "C1", name: "Alpha",
                     pois: @[TagPoi(id: 1, category: @["Museum", "HotSpot"])]))
  saveObject(TagCity(id: "C2", name: "Beta",
                     pois: @[TagPoi(id: 2, category: @["Park"])]))

  # value in a seq[object] field checks its string/seq[string] fields
  let cities = select(TagCity).where("HotSpot" in pois).all
  assert cities.len == 1 and cities[0].name == "Alpha"
  assert select(TagCity).where("Park" in pois).all[0].name == "Beta"
  assert select(TagCity).where("Unknown" in pois).count == 0

  # SQL-style field in list also works on seq fields
  assert select(TagCity).where(pois in ["HotSpot"]).all[0].name == "Alpha"

  # negated forms (Nim spelling `notin`)
  let other = select(TagCity).where("HotSpot" notin pois).all
  assert other.len == 1 and other[0].name == "Beta"
  assert select(TagCity).where(pois notin ["HotSpot"]).all[0].name == "Beta"

  Kill:
    ^TagCity
    ^TagPoi

proc testGeoQueries() =
  Kill:
    ^GeoCity
    ^%GeoCityNAME
  let origin = initGeoPoint(50.1106, 8.6822)   # Frankfurt
  saveObject(GeoCity(id: "F", name: "Frankfurt", pos: origin))
  saveObject(GeoCity(id: "M", name: "Mainz",
                     pos: initGeoPoint(50.0, 8.2711)))
  saveObject(GeoCity(id: "B", name: "Berlin",
                     pos: initGeoPoint(52.52, 13.405)))

  assert loadObject[GeoCity](@["F"]).pos == origin
  assert distanceKm(origin, origin) == 0.0
  assert distanceSquaredKm(origin, origin) == 0.0
  assert withinRadius(origin, origin, 0.1)

  # radius search (function and method spelling)
  var names: seq[string]
  for c in select(GeoCity).where(withinRadius(pos, origin, 40.0)):
    names.add c.name
  names.sort()
  assert names == @["Frankfurt", "Mainz"]

  names = @[]
  for c in select(GeoCity).where(pos.withinRadius(origin, 40.0)):
    names.add c.name
  names.sort()
  assert names == @["Frankfurt", "Mainz"]

  # square around the center and an explicit bounding box
  names = @[]
  for c in select(GeoCity).where(withinSquare(pos, origin, 40.0)):
    names.add c.name
  names.sort()
  assert names == @["Frankfurt", "Mainz"]

  let box = initGeoBox(49.9, 50.2, 8.0, 8.8)
  names = @[]
  for c in select(GeoCity).where(withinBox(pos, box)):
    names.add c.name
  names.sort()
  assert names == @["Frankfurt", "Mainz"]

  # combined with an indexed predicate
  let one = select(GeoCity).where(name == "Mainz" and
                                  withinRadius(pos, origin, 40.0)).all
  assert one.len == 1 and one[0].name == "Mainz"
  assert select(GeoCity).where(withinRadius(pos, origin, 1.0)).count == 1

  Kill:
    ^GeoCity
    ^%GeoCityNAME

when isMainModule:
  suite "SQL query layer":
    test "scan": testScan()
    test "where (scan)": testWhereScan()
    test "where (index)": testWhereIndex()
    test "like": testLike()
    test "or": testOr()
    test "group by": testGroupBy()
    test "order by": testOrderBy()
    test "first and iterators": testFirstAndItems()
    test "delete all": testDeleteAll()
    test "text form": testTextForm()
    test "multi subscript records": testMultiSubscriptRecords()
    test "nested field paths": testNestedFields()
    test "join": testJoin()
    test "join on ref": testJoinRef()
    test "in queries": testInQuery()
    test "geo queries": testGeoQueries()
