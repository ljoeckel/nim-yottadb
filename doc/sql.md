# SQL-like queries (`ydbsql`)

`ydbsql` is a small query layer on top of the object serialization
(`ydbser`). It answers `where`/`order by`/`limit` over the records of a Nim
object type, using the `{.INDEX.}` pragma to avoid table scans where possible.

```nim
import yottadb

type
  City = object
    name {.INDEX: "id".}: string
    country: string
    population {.INDEX: "id".}: int

for city in select(City).where(country == "CH").orderBy(name).limit(10):
  echo city.name
```

The text form is equivalent and is compiled to the same traversal:

```nim
for city in sql(City, "WHERE country = 'CH' ORDER BY name LIMIT 10"):
  echo city.name
```

## Prerequisites

`ydbsql` works on the layout produced by `saveObject`:

- a record is one tree, the record key has a fixed number of subscripts
  (`saveObject(id, obj)` -> depth 1, `saveObject(@[country, city], obj)` ->
  depth 2);
- `{.INDEX: "idField".}` fields are additionally stored as
  `^%<Type><FIELD>(value, record key...)`, see
  [object_serialization.md](object_serialization.md#indexing).

Both are maintained automatically by `saveObject`/`deleteObject`, so a query
layer never has to write index entries itself.

**Upgrading:** index entries written by older versions use
`(value, idFieldValue)` instead of `(value, record key...)`. Queries ignore such
entries (the referenced record cannot be found), but the nodes linger - `Kill`
the `^%<Type><FIELD>` globals and re-save the records once.

## The typed builder

```nim
select(T, keyDepth = 1, prefix = @[])   # start a query over T
  .where(field == value)                # add a predicate (several times = AND)
  .orderBy(field) / .orderByDesc(field) # add an order key
  .limit(n) / .offset(n)                # paging
```

`select` has two forms - `select(Person)` (the global name defaults to the type
name) and `select[Person]("^People")` for an explicit global.

Field names and value types are checked by the compiler: `where(age > "x")` and
`where(nosuchfield == 1)` do not compile.

A nested field is addressed with a dot path, exactly as in Nim:

```nim
for c in select(Customer).where(home.city == "Gata de Gorgos"):
  echo c
```

Paths work with every predicate and with `orderBy`/`orderByDesc`, and they may
be mixed with top level fields (`where(name != "Cid" and home.city == "Bern")`).
Only top level fields can carry an index, so a predicate on a nested path is
always answered by a scan.

Supported predicates:

| predicate              | meaning                                       | index |
| ---------------------- | --------------------------------------------- | ----- |
| `f == v`, `f != v`     | equality (for a `seq` field: any/all elements) | `==`  |
| `f < v`, `f <= v`, `f > v`, `f >= v` | comparison of numbers, strings, enums | – |
| `f.startsWith(v)`      | string prefix                                 | yes   |
| `f.contains(v)`        | substring / element                           | –     |
| `f.endsWith(v)`        | string suffix                                 | –     |
| `f like v`             | SQL `LIKE` pattern: `%` any run, `_` one char | literal prefix |
| `like(f, v)`           | the same, call syntax                         | literal prefix |
| `f in [v1, v2]`        | SQL `IN`: `f` equals one of the values        | –     |
| `f notin [v1, v2]`     | SQL `NOT IN`                                  | –     |
| `v in f`               | membership in a `seq` or substring in a string| –     |
| `v notin f`            | negated membership                            | –     |
| `f between lo and hi`  | inclusive range `lo <= f <= hi`               | –     |

Predicates are combined with `and` and `or`; `and` binds tighter (as in SQL) and
parentheses group:

```nim
where(city == "Bern" or city == "Zug")                       # union
where((city == "Bern" or city == "Zug") and age > 40)        # group + AND
where(city == "Bern" and age > 35 or name == "Frank")        # (Bern AND >35) OR Frank
select(City).where(city == "Bern" or city == "Zug").where(age > 40)
#   each `where` call is one group; groups are AND-ed
```

A query matches when *every* `where` group matches, and a group when at least one
of its alternatives (the `or` branches) matches.

SQL habit: `where(city = "Zug")` works too - Nim parses it as a named argument,
which the macro rewrites to `==`. Nim only accepts `=` in some positions
(`where(city = "x")`, at the end of an `and`/`or` chain, in parentheses), so
`==` stays the safe spelling.

`like` is a command call in Nim (`city like "%a%"` is *not* an infix operator), so
all of these work - the parser puts the `and` in different places, the macro
repairs it:

```nim
where(city like "%a%")                              # single condition
where(city like "%a%" and iso3 == "DEU")            # like first
where(iso3 == "DEU" and city like "%a%")            # like last
where(city like "%a%" and iso3 == "DEU" and pop > 1)
where((city like "%a%") and iso3 == "DEU")          # parenthesised
where(like(city, "%a%") and iso3 == "DEU")          # call syntax
select(City).where(city like "%a%").where(iso3 == "DEU")   # chained
```

`like` combines with `or` the same way (`where(name like "%a%" or city = "Basel")`).

`in` works in both SQL and Nim spelling:

```nim
where(iso3 in ["DEU", "CHE"])
where(city in @["Bern", "Zug"])
where("HotSpot" in category)       # seq[string] membership
where("HotSpot" in pois)           # seq[object]: string fields of elements
where(iso3 notin ["DEU", "ESP"])  # SQL NOT IN (Nim spelling is notin)
where("Unknown" notin pois)
```

`between` is inclusive (`low <= field <= high`) and also accepts call or method
syntax (`between(age, 18, 30)`, `age.between(18, 30)`):

```nim
where(population between 1000000 and 2000000)
```

Getting the result:

```nim
q.all        # seq[T]
q.count      # int, no seq is built
q.first      # Option[T]
q.deleteAll  # int, deletes every matching record incl. its index entries
for row in q: ...   # iterator
```

## Grouping and aggregation

`groupBy` aggregates the rows the query selects and returns a `seq` of named
tuples, sorted by the group keys:

```nim
# total population per country (`iso3` is a field of City)
for r in select(City, keyDepth = 2).groupBy(iso3, sum(population)):
  echo r.iso3, " ", r.population       # r.population is the sum
```

Plain field names are the group keys, the rest are aggregates:

| aggregate | meaning |
| --- | --- |
| `sum(f)` | sum of `f`(numbers; `+=` for anything else) |
| `count()` | number of records in the group (also `count(f)`) |
| `min(f)`, `max(f)` | smallest / largest value (`<`/`>`) |
| `avg(f)`, `mean(f)` | arithmetic mean, always a `float` |

An aggregate is named after its field, or explicitly with `name = agg(field)`:

```nim
for r in select(City, keyDepth = 2).groupBy(iso3, adm = admin_name,
                                            cities = count(),
                                            total = sum(population),
                                            biggest = max(population)):
  echo r.iso3, "/", r.adm, ": ", r.cities, " cities, ", r.total, " people"

# without an aggregate the distinct key values are returned (SELECT DISTINCT)
for r in select(City, keyDepth = 2).groupBy(iso3):
  echo r.iso3
```

The aggregation runs over the records the query selects, so filters, ordering
and paging apply to its *input*:

```nim
select(Person).where(age > 40).groupBy(city, n = count())
select(Person).orderBy(age).limit(100).groupBy(city, oldest = max(age))
```

The result is a `seq`, so it can be sorted or sliced afterwards:

```nim
var rows = select(City, keyDepth = 2).groupBy(iso3, total = sum(population))
rows.sort(proc (a, b: auto): int = cmp(b.total, a.total))   # import std/algorithm
for r in rows[0 .. 4]: echo r.iso3, " ", r.total
```

A `having` on the `groupBy` result filters the aggregated rows by group keys
and aggregate aliases, like SQL `HAVING`:

```nim
let rows = select(City, keyDepth = 2).groupBy(iso3, cnt = count())
                 .having(cnt > 1)
```

There is no `ORDER BY <aggregate>` in the query DSL; sort the result in Nim.

## Joins

Two tables are joined on one field each. Fields may be unqualified, qualified by
type name (`User.id == Order.customerId`), or qualified by the loop variables
(`u.id == o.customerId`):

```nim
for (u, o) in select(User).join(Order, id == customerId):
  echo u.name, " buys ", o.item
```

This is the equivalent of

```sql
SELECT user.name, order.item
  FROM user INNER JOIN order ON user.id = order.customerId
```

Both arguments may be a type (`User`, the whole table) or a `select` query,
which brings its own filters, ordering and paging:

```nim
select(User).join(Order, id == customerId)                    # type + type
select(User).where(city == "Bern").join(Order, id == customerId)
join(User, select(Order).where(item like "HDD%"), id == customerId)
join(User, Order, on = id == customerId)                      # SQL habit
```

The condition names one field of the left row and one field of the right row,
in either order. When a name exists in both types, qualify it with the type
name (`User.id == Order.customerId`); nested paths work as usual
(`Employee.home.city == Customer.city`).

`join` is the SQL `INNER JOIN`: only rows that find a match appear. For the
`LEFT JOIN` use `leftJoin` - every left row is kept, and a row without a match
comes back as `none`:

```nim
for (u, o) in select(User).leftJoin(Order, id == customerId):
  if o.isSome: echo u.name, " buys ", o.get().item
  else: echo u.name, " has no orders"
```

`rightJoin` is the mirror image: every *right* row is kept, so the result is
`(Option[left], right)` and a right row without a match comes back as `none` on
the left:

```nim
for (u, o) in select(User).rightJoin(Order, id == customerId):
  if u.isSome: echo u.get().name, " buys ", o.item
  else: echo "unknown customer buys ", o.item
```

`fullJoin` keeps both sides: a match is `(some(left), some(right))`, a left row
without a match is `(some(left), none)` and a right row without a match is
`(none, some(right))`:

```nim
for (u, o) in select(User).fullJoin(Order, id == customerId):
  if u.isSome and o.isSome: echo u.get().name, " buys ", o.get().item
  elif u.isSome: echo u.get().name, " has no orders"
  else: echo "unknown customer buys ", o.get().item
```

All four spellings take the same arguments and the same left/right `select`
queries, so `select(User).where(city == "Bern").leftJoin(...)` works too. A
filter on the sliced side does not drop the preserved rows - they simply come
back with `none`.

Getting the result:

```nim
j.all        # seq[(left, right)]
             #   left join:  seq[(left, Option[right])]
             #   right join: seq[(Option[left], right)]
             #   full join:  seq[(Option[left], Option[right])]
j.count      # int (a preserved row without a match counts 1)
j.first      # Option[(left, right)]
for (l, r) in j: ...
```

How it runs: the left side is traversed as usual (`where`, `orderBy`,
`limit`, `offset` of the left query apply to the left rows), and for every left
row the right side is asked for the rows whose join field matches. That lookup
is a direct record lookup when the right join field is the type's single
`{.ID.}` field, an index hit when the right join field has an `{.INDEX.}`
pragma, and a filtered scan of the right table otherwise, so index the right
side of a join when the tables are large. Filters of the right query restrict
the matches, its `orderBy` sorts the matches of each left row, and its
`limit`/`offset` are ignored.

The keys are compared as the canonical text that the index stores
(`indexValueOf`), so an `int` field and a `string` field can be joined when their
texts are equal.

## Geospatial queries

`GeoPoint` (from `ydbgeo`, re-exported by `yottadb`) is a plain object with
`lat` and `lon` floats. It serializes inline as a nested object field:

```nim
type City = object
  id {.ID.}: string
  name {.INDEX: "id".}: string
  pos: GeoPoint
```

`where` accepts spatial predicates on a `GeoPoint` field:

```nim
let center = initGeoPoint(50.1106, 8.6822)   # Frankfurt
let box = initGeoBox(49.9, 50.2, 8.0, 8.8)

for c in select(City).where(withinRadius(pos, center, 50.0)):
  echo c.name, " ", distanceKm(c.pos, center)

for c in select(City).where(withinSquare(pos, center, 50.0)):
  echo c.name

for c in select(City).where(withinBox(pos, box)):
  echo c.name
```

`withinRadius` and `withinSquare` also support method syntax
(`pos.withinRadius(center, 50.0)`). Distances are great-circle distances in
kilometers (`distanceKm`, `distanceMeters`, `distanceSquaredKm`);
`boundingBox(center, radiusKm)` returns the `GeoBox` containing a radius.
Spatial predicates are not index-backed, so combine them with an indexed
predicate to narrow the candidate set:

```nim
select(City).where(iso3 == "DEU" and withinRadius(pos, center, 100.0))
``` A single `{.REF.}` field joins by the id stored in its owning
record, so a reference can be joined to the referenced type's `{.ID.}` field
without resolving the referenced object first.

## The text form

```nim
sql(Type, """SELECT * FROM Type
             WHERE age >= 30 AND name LIKE 'A%'
             ORDER BY name DESC, age
             LIMIT 10 OFFSET 5""")
```

- `SELECT * FROM <Type>` is optional (the type is the macro argument), the
  remaining clauses may be given on their own.
- `WHERE` takes `field <op> value` conditions joined with `AND`;
  `<op>` is `=`, `==`, `!=`, `<>`, `<`, `<=`, `>`, `>=` or `LIKE`.
  `LIKE` takes a SQL pattern: `'x%'` (prefix), `'%x%'` (contains), `'%x'`
  (suffix), `'h_m'` (`_` = exactly one character).
- Values are single or double quoted strings, numbers or bare words; they are
  converted to the field type (`toFieldValue`), so `WHERE age >= '30'` works as
  well, and a value that does not fit the field type is a compile error.
- `ORDER BY f [ASC|DESC], ...`, `LIMIT n`, `OFFSET n` as expected.

`sql(...)` returns a `seq[T]`; use the builder if you want `count`, `first`,
`deleteAll` or a lazy iterator.

## How a query is executed

The traversal is chosen at runtime, in this order:

1. **`orderBy` on an indexed field** – the index is walked in value order, so
   `LIMIT` stops early and nothing has to be sorted. YottaDB collates canonical
   numbers numerically, so an indexed numeric field is ordered numerically.
2. **An indexable predicate** (`==`, `startsWith` or `like "prefix%"` on an
   indexed field) – only the matching index entries are loaded. With `or`, the
   hits of all alternatives are unioned (and de-duplicated) when *every*
   alternative has an indexable condition; as soon as one alternative has not
   (`city == "Bern" or age > 40`), the table is scanned.
3. **Otherwise** – the global is scanned: all record keys with `keyDepth`
   subscripts below `prefix` are loaded and filtered.

Every loaded record is checked against *all* predicates (including the ones the
index produced the candidate for), so an index hit is a candidate, never a
trusted result (that also makes stale index entries
harmless). A query uses at most one index; the remaining predicates are applied
to the loaded records.

`all` sorts the result in memory whenever the query has an `orderBy` and the
traversal was not already ordered by it (multiple order keys always sort in
memory). `items` yields in traversal order, so use `all` if you rely on
`orderBy`.

## Examples

```nim
# index lookup
let bern = select(Person).where(city == "Bern").all

# scan + filter, sorted in memory, first 5 rows
let oldest = select(Person).where(age > 40).orderByDesc(age).limit(5).all

# prefix search on an index, count only
let n = select(Person).where(name.startsWith("A")).count

# SQL LIKE: a literal prefix uses the index, the rest is matched per record
for city in select(City, keyDepth = 2).where(city like "%heim%"):
  echo city.iso3, " ", city.city

# multi subscript records, restricted to one subtree
for city in select(City, keyDepth = 2, prefix = @["CH"]).orderBy(name):
  echo city.name

# delete everything that matches, index entries included
discard select(Person).where(city == "Zug").deleteAll
```

## Limitations

- Nested paths (`home.city`) work in `where`/`orderBy`, but are never
  index-served, and `groupBy` accepts top level fields only.
- A join takes exactly one equality condition (no `AND`/`OR` in `ON`, no outer
  joins) and joins two tables, not a chain of them. Joins cannot be combined
  with `groupBy`.
- The index of a field is `^%<Type><FIELD>`, where `<Type>` is the type name
  as spelled and `<FIELD>` the field name upper cased without underscores
  (`user_id` -> `^%OrderUSERID`).
- No joins and no projections. A query uses one index group; an
  `or` chain is only index-served when every alternative is indexable.
- `endswith`/`%x` has no index support (full scan), and `like`/`startsWith`
  only use an index for the literal prefix of the pattern (`"%heim%"` scans,
  `"Heim%"` walks the index).
- `like` is case sensitive (`%a%` does not match `"Alice"`).
- A `where` on a `seq` field compares by element, which matches the index; use
  `contains` for "any element contains this substring".
- Ordering by an indexed field costs a record load per index entry; ordering
  without an index costs a full scan plus an in-memory sort.
