# Object Serialization
You can serialize a object tree to the database.
The code uses parts from the the [`bingo`](https://github.com/planetis-m/bingo) framework but is not dependent on.

Serialization stores an object tree as **one MUMPS tree** below the global of the saved type. The record id is the first subscript, each field becomes a subscript below it. Fields that are objects, tuples or sequences of objects are stored *inline* below the field name - they do **not** get a global of their own:

```
^Customer(1,id)=1
^Customer(1,name)="Lothar Joeckel"
^Customer(1,profile,customerType)=1
^Customer(1,profile,serviceLevel)=2
^Customer(1,address,street)="Gartenweg 1"
^Customer(1,address,zip)=1234
^Customer(1,address,city)="Luzern"
^Customer(1,addresses,0,street)="Bachstrasse 14"
^Customer(1,addresses,1,street)="Gartenweg 5"
```

Keeping the embedded objects in the parent tree means that

- two fields of the same type (`home: Address` and `work: Address`) do not overwrite each other,
- a nested `Address` and a top level `^Address(1)` record are independent,
- saving, loading and deleting a record only touches one global, and `deleteObject` is a single tree delete.

Note for data written by older versions: embedded objects used to live in a global per type (`^Address(1,"city")`, `^Profile(1,...)`, `^Sibling(...)` for `seq[object]`). Such records have to be re-saved to migrate them to the inline layout.

To save the object, simply pass the id and the object to the `saveObject` proc.
The id can be build using seq:[string].
```nim
saveObject(@[$id], obj)
````
To load the object back simply call the `loadObject` proc with the id.
```nim
var customer = loadObject[Customer](@[$id])
```
To delete a object call
```nim
deleteObject[Customer](@[$id])
```
### Supported Datatypes
Currently the following Data-types are supported:
... list of types ....
- string
- uint 8,16,32,64, int 8,16,32,64
- ranges
- float ....
- char
- bool
- enum
- seq of simple and complex types
- set's

## Indexing
Fields of a type can be indexed by adding the `.INDEX.` pragma where the parameter (g.E. 'id') references the id field.

The index(es) are automatically created, modified or deleted by the saveObject and deleteObject methods.

If a field changes then saveObject also handles the proper update to the index.

```nim
Registration = object of RootObj
        id: int = -1
        formId: string = "form"
        name: string
        password: string
        email {.INDEX: "id".} : string
        message: string
        country {.INDEX: "id".} : string
        plan: string = "starter"
        terms : bool
        status: string
        time: string
```
For each index a separate global is created. Index globals always start with
`^%`, followed by the type name as spelled and the upper-cased field name:

    ^%<Type><FIELD>(value, record subscripts...)

so a record saved as `saveObject(@["CH", "Zug"], city)` is indexed as
`^%CityNAME("Zug","CH","Zug")=""`. Single subscript records keep the short
form (`^%RegistrationEMAIL("lothar@web.de",4)=""`). Index values are compared
as text; enums (including `bool`) are indexed by their ordinal and numbers by
their canonical text, so they also sort numerically.

`<Type>` keeps the case of the type name; `<FIELD>` is upper cased and has
everything that a YottaDB global name cannot contain removed, so a field
`user_id` of `Order` is indexed as `^%OrderUSERID` (YottaDB allows only letters
and digits in a global name). Two fields of one type cannot collide that way,
because Nim identifiers ignore underscores and compare case insensitively.

Indexes can be used by the query layer, see [sql.md](sql.md).
```
List ^%RegistrationEMAIL
^%RegistrationEMAIL("lothar.joeckel@gmail.com",1)=""
^%RegistrationEMAIL("lothar.joeckel@web.de",3)=""
^%RegistrationEMAIL("lothar@web.de2",4)=""

List ^%RegistrationCOUNTRY
^%RegistrationCOUNTRY("Spain",1)=""
^%RegistrationCOUNTRY("Switzerland",3)=""
^%RegistrationCOUNTRY("Switzerland",4)=""
```     

## Primary keys and references

A field marked with `{.ID.}` is the primary key of its type. The record key no
longer has to be passed to `saveObject` / `deleteObject`:

```nim
type
  POI = object
    id {.ID.}: int
    poi_name {.INDEX: "id".}: string

var poi = POI(id: 107, poi_name: "Bahnhof")
saveObject(poi)                  # ^POI("107", ...)
deleteObject(poi)                # deletes ^POI("107")
```

Several `{.ID.}` fields form a composite key; their values become the
subscripts in declaration order. The ID field must be a string, number, char
or enum.

An object field marked `{.REF.}` - either a single object or a `seq[object]` -
does not embed its value(s). The record only stores the primary key of each
referenced object, while the objects themselves are saved in the global of
their own type:

```nim
type
  City = object
    id {.ID.}: string
    pois {.REF.}: seq[POI]
    poi {.REF.}: POI

let city = City(id: "C1", pois: @[POI(id: 107, poi_name: "Bahnhof")],
                poi: POI(id: 108, poi_name: "Dom"))
saveObject(city)
```

writes

```
^POI("107","id")=107
^POI("107","poi_name")="Bahnhof"
^POI("108","id")=108
^POI("108","poi_name")="Dom"
^City("C1","pois",0)="107"
^City("C1","poi")="108"
```

- `saveObject` saves the referenced records too (cascade) and replaces the id
  list, so removed elements leave no stale ids. Referenced records are never
  deleted; deleting the owner deletes only the id list.
- `loadObject[City]` resolves every id with `loadObject[POI]` and **raises
  `YdbError`** when a referenced record is missing (a dangling reference).
- `deleteObject[City]` still works when a referenced record is already gone.
- An index on a `{.REF.}` field indexes the ids without loading the records:
  `pois {.REF, INDEX: "id".}` gives `^%CityPOIS("107","C1")=""`, and a
  single reference `poi {.REF, INDEX: "id".}` gives
  `^%CityPOI("108","C1")=""`.
- `{.REF.}` is valid on single object fields and `seq[object]` fields and
  requires the referenced type to have exactly one `{.ID.}` field.
- Add `{.LAZY.}` next to `{.REF.}` to defer deserialization:

  ```nim
  type
    City = object
      id {.ID.}: string
      poi {.REF, LAZY.}: POI
      pois {.REF, LAZY.}: seq[POI]

  let city = loadObject[City](@["C1"])                # ^POI not loaded yet
  let full = loadObject[City](@["C1"], lazy = false)   # resolves ^POI now
  ```

  `loadObject` defaults to `lazy = true`, leaving lazy fields at their
  defaults; pass `lazy = false` for an eager load. The flag applies recursively
  to nested objects and referenced records, so an eager load resolves every
  `{.REF, LAZY.}` field in the loaded graph.

### Example:
```nim
type 
  Address* = object of RootObj
    street*: string
    zip*: uint
    city*: string
    state*: string

  CustomerSets = object of RootObj 
    setI: set[int8] # int8, int16
    setU: set[byte] # uint8, byte, uint16
    setC: set[char]
    setE: set[CustomerType]

  CustomerType = enum
    Good, Bad, Uggly, Stammkunde, Laufkundschaft, Firma, Sonstiges

  Customer* = object of RootObj
    id: int
    address: Address
    isGoodCustomer: bool
    charX: char = 'X'
    name: string
    first_name: string
    dob: int
    ct: CustomerType
    keywords: seq[string]
    int32F: int32
    float32F: float32
    setI: set[int8]
    setU: set[uint8]
    setRange: set[10.uint8..99.uint8]
    setEnum: set[CustomerType]
    hSet: HashSet[string]
    custsets: CustomerSets

  Gender = enum
    male, female

  Relation = enum
    biological, step
    
  Responder = object of RootObj
    id: int
    isCustomer: bool = true
    custcode: char = 'x'
    fl64: float64 = 345.9393993
    name: string
    gender: Gender
    occupation: string
    age: int
    siblings: seq[Sibling]
    keywords: seq[string]

  Sibling = object of RootObj
    sex: Gender
    birthYear: int
    relation: Relation
    alive: bool
    keywords: seq[string]
    setI: set[int8]
    setU: set[uint8]
    setRange: set[10.uint8..99.uint8]
    setEnum: set[CustomerType]
```
Using the type is fairly simple:
```nim
proc newCustomer(id: int): Customer =
  result =
    Customer(id: id, int32F:456, float32F:3.456, isGoodCustomer: true, charX:'Y', 
    name:"Jöckel", first_name:"Lothar", dob:211258, ct:Uggly, keywords: @["Besteller", "Versender"],
    address: Address(street: "Bachstrasse 14", zip:6055, city:"Buchs", state:"AG"),
    setI:{1,9,4,127},
    setU:{11,99,245},
    setRange:{11, 99, 45},
    setEnum:{Laufkundschaft, Stammkunde},
    hSet: toHashSet(["abc","xyz","asdf"]),
    custsets:CustomerSets(setI:{1,9,4,127}, setU:{11,99,245}, setC:{'z','t','e'}, setE:{Laufkundschaft, Stammkunde}),
    )

    
var responder: Responder(id: id, name: "John Smith", gender: male, occupation: "student", age: 18, siblings: @[
          Sibling(
            sex: female, birthYear: 1991, relation: biological, alive: true,
            setI:{1,9,4,127},
            setU:{11,99,245},
            setRange:{11, 99, 45},
            setEnum:{Good, Bad, Uggly, Stammkunde, Laufkundschaft, Firma, Sonstiges}
          ),
          Sibling(
            sex: male, birthYear: 1989, relation: step, alive: true, keywords: @["Stark", "Regen"],
            setI:{1,9,4,127},
            setU:{11,99,245},
            setRange:{11, 99, 45},
            setEnum:{Laufkundschaft, Stammkunde}
          )
        ],
        keywords: @["Achtung", "Gefahrt"],
        )

 store(@[$id], responder)

var customer: Customer
load(@[$i], customer)
echo "customer id:", customer.id, " name:", customer.name

var responder: Responder
load(@[$i], responder)
echo "responder id:", responder.id, " name:", responder.name
for sibling in responder.siblings:
  echo "  sibling:", sibling
```
For each top level record there is exactly one global - the embedded objects are
nested inside it.
```nim
List ^Customer
^Customer(1,"address","city")="Buchs"
^Customer(1,"address","state")="AG"
^Customer(1,"charX")="Y"
^Customer(1,"ct")=2
^Customer(1,"custsets","setC",0)="e"
^Customer(1,"custsets","setC",1)="t"
^Customer(1,"custsets","setC",2)="z"
^Customer(1,"dob")=211258
^Customer(1,"first_name")="Lothar"
...
```
```nim
List ^Responder
^Responder(1,"age")=18
^Responder(1,"custcode")="x"
^Responder(1,"fl64")=345.9393993
^Responder(1,"siblings",0,"alive")="true"
^Responder(1,"siblings",0,"birthYear")=1991
^Responder(1,"siblings",0,"relation")=0
...
```

