import macros, strutils, strformat, options, tables, sets, json
import ydbimpl
import ydbtypes
import libs/libydb

# Public API
proc deleteObject*[T](subs: seq[string], globalName: string = $typeof(T));
proc deleteObject*[T: object](o: T, globalName: string = $typeof(T));
proc saveObject*[T: object](subs: seq[string]; o: T, globalName: string = $typeof(T));
proc saveObject*[T: object](o: T, globalName: string = $typeof(T));
proc loadObject*[T](subs: seq[string], globalName: string = $typeof(T),
                    lazy: bool = true): T;
proc tryLoadObject*[T](subs: seq[string], globalName: string = $typeof(T),
                       lazy: bool = true): Option[T];



# Private API
proc store(global: string, subs: seq[string], k: string; x: bool);
proc store(global: string, subs: seq[string], k: string; x: char);
proc store(global: string, subs: seq[string], k: string; x: string);
proc store[T: SomeNumber](global: string, subs: seq[string], k: string; x: T);
proc store[T: enum](global: string, subs: seq[string], k: string; x: T);
proc store[S, T](global: string, subs: seq[string], k: string; x: array[S, T]);
proc store[T](global: string, subs: seq[string], k: string; x: seq[T] | SomeSet[T] | set[T]);
proc store[K, V](global: string, subs: seq[string], kv: string; o: (Table[K, V]|OrderedTable[K, V]));
proc store[T](global: string, subs: seq[string], k: string; o: Option[T]);
proc store[T](global: string, subs: seq[string], k: string; o: T);
proc storeRef[T](global: string, subs: seq[string], k: string; x: seq[T]);
proc storeRef[T: object](global: string, subs: seq[string], k: string; x: T);

proc load(global: string, subs: seq[string], k: string; x: var bool; lazy: bool = true);
proc load(global: string, subs: seq[string], k: string; x: var char; lazy: bool = true);
proc load(global: string, subs: seq[string], k: string; x: var string; lazy: bool = true);
proc load[T: var SomeNumber](global: string, subs: seq[string], k: string; x: var T; lazy: bool = true);
proc load[T: enum](global: string, subs: seq[string], k: string; x: var T; lazy: bool = true);
proc load[T](global: string, subs: seq[string], k: string; x: var set[T]; lazy: bool = true);
proc load[S, T](global: string, subs: seq[string], k: string; x: var array[S, T]; lazy: bool = true);
proc load[T: var SomeSet](global: string, subs: seq[string], k: string; x: var T ; lazy: bool = true);
proc load[T](global: string, subs: seq[string], k: string; x: var seq[T]; lazy: bool = true);
proc load[K, V](global: string, subs: seq[string], kv: string; o: var (Table[K, V]|OrderedTable[K, V]); lazy: bool = true);
proc load[T](global: string, subs: seq[string], k: string; o: var Option[T]; lazy: bool = true);
proc load[T](global: string, subs: seq[string], k: string; o: var T; lazy: bool = true);
proc load[T: var object](gbl: string, subs: seq[string]; o: var T; lazy: bool = true);
proc loadRef[T](global: string, subs: seq[string], k: string; x: var seq[T]; lazy: bool = true);
proc loadRef[T: object](global: string, subs: seq[string], k: string; x: var T; lazy: bool = true);

proc delete(global: string, subs: seq[string], k: string; x: bool);
proc delete(global: string, subs: seq[string], k: string; x: char);
proc delete(global: string, subs: seq[string], k: string; x: string);
proc delete[T: SomeNumber](global: string, subs: seq[string], k: string; x: T);
proc delete[T: enum](global: string, subs: seq[string], k: string; x: T);
proc delete[S, T](global: string, subs: seq[string], k: string; x: array[S, T]);
proc delete[T](global: string, subs: seq[string], k: string; x: seq[T] | SomeSet[T] | set[T]);
proc delete[K, V](global: string, subs: seq[string], kv: string; o: (Table[K, V]|OrderedTable[K, V]));
proc delete[T](global: string, subs: seq[string], k: string; o: Option[T]);
proc delete[T](global: string, subs: seq[string], k: string; o: T);

#-----------------------------
# Node access helpers
#-----------------------------
# The serialization routines work with `(global, subscripts)` pairs. Point
# operations go through one thread-local *view* key (`setKeyView`): `YdbKey`
# only points at the caller's strings, so a set/get/delete allocates nothing.
# Subscript walks need an owned key (YottaDB writes the result into it), so
# every walk creates one `walkKey` - once per walk, not per element.

var nodeKey {.threadvar.}: YdbKey

proc keyOf(name: string, subs: openArray[string]): var YdbKey =
  ## Zero-copy key for `name` + `subs`.
  ## Only usable for the operation that follows: the next `keyOf` call reuses
  ## the key, and `subs`/`name` must stay alive until then.
  nodeKey.setKeyView(name, subs)
  nodeKey

proc keyOf(name: string, subs: openArray[string], last: string): var YdbKey =
  ## Zero-copy key for `name` + `subs` + `last`.
  nodeKey.setKeyView(name, subs)
  nodeKey.addSub(last)
  nodeKey

proc setNode(name: string, subs: openArray[string], value: string) =
  ydb_set(keyOf(name, subs), value)

proc deleteNode(name: string, subs: openArray[string], deltype: uint) =
  ydb_delete(keyOf(name, subs), deltype)

proc dataNode(name: string, subs: openArray[string]): int =
  ydb_data(keyOf(name, subs))

proc walkKey(name: string, subs: openArray[string]): YdbKey =
  ## Owned cursor key at `name(subs...)`; `subs` ends with `""` when the last
  ## level is walked with `ydb_subscript_next`.
  result = initYdbKey(name)
  for sub in subs:
    result.addSub(sub)

#-----------------------------
# Index management
#-----------------------------

template INDEX*(id: string) {.pragma.}
## Marks a field as indexed: `name {.INDEX: "id".}: string` keeps
## `^%<Type>NAME(value, id)` up to date on save/delete. Index globals start
## with `%`, keep the type name's case, and upper-case the field name (which
## is also stripped of everything that a YottaDB global name cannot contain),
## so `user_id` of `Order` is indexed as `^%OrderUSERID`.

template ID*() {.pragma.}
## Marks the primary key field of a type: `id {.ID.}: int`.
##
## `saveObject(o)` and `deleteObject(o)` then derive the record key from the
## field value instead of the caller passing it, and `{.REF.}` fields store
## only the value of this field. Several `{.ID.}` fields form a composite key
## (subscripts in declaration order); `{.REF.}` requires exactly one.

template REF*() {.pragma.}
## Marks an object field - a single object or a `seq[object]` - that stores
## only the primary key field(s) in the owning record, while the referenced
## object(s) live in the global of their own type:
##
## .. code-block:: nim
##   type
##     POI = object
##       id {.ID.}: int
##     City = object
##       pois {.REF.}: seq[POI]
##       poi {.REF.}: POI
##
## Saving writes `^POI(<id>, ...)` for every referenced object,
## `^City(subs..., "pois", 0) = <id>` for a list element and
## `^City(subs..., "poi") = <id>` for a single reference. Loading resolves the
## ids back to objects and raises `YdbError` when a referenced record is
## missing. Deleting the owning record removes only the stored ids, never the
## referenced records.

template LAZY*() {.pragma.}
## Marks a `{.REF.}` field to be deserialized only when eager loading is
## requested. `loadObject(T, ..., lazy = true)` leaves lazy fields at their
## defaults; `loadObject(T, ..., lazy = false)` resolves them too:
##
## .. code-block:: nim
##   type
##     City = object
##       id {.ID.}: string
##       poi {.REF, LAZY.}: POI
##
##   let city = loadObject[City](@["C1"])              # ^POI is not loaded yet
##   let full = loadObject[City](@["C1"], lazy = false) # resolves ^POI now

type
  IndexEntry = object
    field: string        # indexed field, e.g. "name"
    idField: string      # field holding the record id, e.g. "id"
    indexGlobal: string  # e.g. "^%CustomerNAME"

func tableName(global: string): string =
  ## The data global without the leading `^` (and `%`) prefix.
  result = global
  if result.startsWith("^"): result = result[1 .. ^1]
  if result.startsWith("%"): result = result[1 .. ^1]

func indexNamePart*(field: string): string =
  ## The part of an index global that comes from the field name: `name` ->
  ## "NAME", `user_id` -> "USERID".
  ##
  ## A YottaDB global name may only contain letters and digits, so underscores
  ## and everything else are dropped. That cannot make two fields of one type
  ## collide: Nim identifiers ignore underscores and compare case insensitively
  ## (except for the first character), so `user_id`, `userId` and `USERID` are
  ## the same field name for the compiler.
  for c in field:
    if c.isAlphaNumeric:
      result.add toUpperAscii(c)
    elif c != '_':
      raise newException(ValueError,
        "ydbser: the field name '" & field & "' cannot be used as an index " &
        "name - it may only contain letters, digits and '_'")

func indexGlobalName(global: string, field: string): string =
  ## The index global for `field` of the table stored in `global`:
  ## `^%<Type><FIELD>`. The `%` prefix marks index globals, the type name
  ## keeps its case, the field name is upper cased and drops characters that a
  ## YottaDB global name cannot contain.
  "^%" & tableName(global) & indexNamePart(field)

func indexValueOf*[T](x: T): string =
  ## Canonical text of an indexed value - what `addIndex` stores as the first
  ## index subscript and what a query has to look up. Enums (including `bool`)
  ## are indexed by their ordinal so that they sort numerically.
  when T is string: x
  elif T is enum: $ord(x)
  else: $x

proc indexGlobal*[T](field: string, globalName: string = $typeof(T)): string =
  ## The global that indexes `field` of `T`, e.g. `"^%CityCITY"` (or
  ## `"^%OrderUSERID"` for a field `user_id`).
  ##
  ## The layout of an entry is `^%<Type><FIELD>(value, record subs...)` - the
  ## record key is stored as index subscripts, so any (multi subscript) record
  ## can be loaded from an index hit.
  indexGlobalName(globalName, field)

proc idValues[T](o: T): seq[string] =
  ## The values of the `{.ID.}` field(s) of `o`, as index text.
  for name, value in fieldPairs(o):
    when value.hasCustomPragma(ID):
      when value is string:
        result.add value
      elif value is SomeNumber or value is char or value is enum:
        result.add indexValueOf(value)
      else:
        raise newException(YdbError,
          "ydbser: the {.ID.} field '" & name & "' of '" & $typeof(T) &
          "' must be a string, number, char or enum")

proc singleId[T](o: T): string =
  ## The single `{.ID.}` value of `o` (used by `{.REF.}` fields).
  let ids = idValues(o)
  if ids.len != 1:
    raise newException(YdbError,
      "ydbser: '" & $typeof(T) & "' needs exactly one {.ID.} field to be " &
      "used as a reference, but has " & $ids.len)
  ids[0]

proc idKey[T](o: T): seq[string] =
  ## The record key derived from the `{.ID.}` field(s) of `o`.
  result = idValues(o)
  if result.len == 0:
    raise newException(YdbError,
      "ydbser: '" & $typeof(T) & "' has no {.ID.} field")

proc indexEntries[T](global: string, o: T): seq[IndexEntry] =
  ## The index globals maintained for `T`, derived from the `{.INDEX: "id".}`
  ## pragmas. `fieldPairs` needs a value, but the pragma values are static.
  for name, value in fieldPairs(o):
    when value.hasCustomPragma(INDEX):
      result.add IndexEntry(field: name,
                            idField: value.getCustomPragmaVal(INDEX),
                            indexGlobal: indexGlobalName(global, name))

proc storedValues(global: string, subs: openArray[string],
                  field: string): seq[string] =
  ## The values `field` currently holds: its node value or - for a seq field -
  ## the values of its child nodes.
  var key = walkKey(global, subs)
  key.addSub(field)
  if ydb_data(key) >= 10:
    key.addSub("")
    var sub: string
    while ydb_subscript_next(key, sub) == YDB_OK:
      let value = ydb_get(key)
      if value.len > 0: result.add value
  else:
    let value = ydb_get(key)
    if value.len > 0: result.add value

proc dropIndex[T](global: string, subs: openArray[string], o: T) =
  ## Remove the index entries of the values the database holds *right now*.
  ## Must run before the new field values are written (or deleted), otherwise
  ## the old values cannot be found and their entries would go stale.
  for e in indexEntries(global, o):
    for old in storedValues(global, subs, e.field):
      var key = @[old]
      key.add subs
      deleteNode(e.indexGlobal, key, YDB_DEL_NODE)

proc addIndexEntry(e: IndexEntry, subs: openArray[string], value: string) =
  ## `^<Table><FIELD>(value, subs...)` - the record key is part of the entry.
  if value.len == 0: return
  var key = @[value]
  key.add subs
  setNode(e.indexGlobal, key, "")

proc addIndex[T](global: string, subs: openArray[string], o: T) =
  ## Create the index entries for the values in `o`.
  for e in indexEntries(global, o):
    for name, value in fieldPairs(o):
      if name == e.field:
        when value.hasCustomPragma(REF):
          # References are indexed by the referenced ids - no lookup of the
          # referenced records is needed.
          when value is seq:
            for elem in value:
              addIndexEntry(e, subs, singleId(elem))
          else:
            addIndexEntry(e, subs, singleId(value))
        elif value is seq[string]:
          for v in value: addIndexEntry(e, subs, v)
        elif value is Option[string]:
          if value.isSome: addIndexEntry(e, subs, value.get())
        elif value is string:
          addIndexEntry(e, subs, value)
        elif value is SomeNumber or value is char or value is enum:
          addIndexEntry(e, subs, indexValueOf(value))

#-----------------------------
# Index lookups (for query layers)
#-----------------------------

iterator indexRecords*[T](field: string, value: string,
                          globalName: string = $typeof(T)): seq[string] =
  ## The record keys (`subs`) of all records whose `field` is exactly `value`.
  var key = initYdbKey(indexGlobal[T](field, globalName))
  key.addSub value
  while ydb_node_next(key) == YDB_OK:
    let subs = key.toSeq()
    if subs.len < 2 or subs[0] != value: break
    yield subs[1 .. ^1]

iterator indexRecordsPrefix*[T](field: string, prefix: string,
                                globalName: string = $typeof(T)): seq[string] =
  ## The record keys of all records whose `field` starts with `prefix`.
  var key = initYdbKey(indexGlobal[T](field, globalName))
  key.addSub prefix
  while ydb_node_next(key) == YDB_OK:
    let subs = key.toSeq()
    if subs.len < 2 or not subs[0].startsWith(prefix): break
    yield subs[1 .. ^1]

iterator indexAll*[T](field: string, globalName: string = $typeof(T),
                      descending = false): (string, seq[string]) =
  ## Every index entry as `(value, record key)` in index (= value) order.
  ## YottaDB sorts canonical numbers numerically, so numeric fields come out in
  ## numeric order.
  var key = initYdbKey(indexGlobal[T](field, globalName))
  while true:
    let rc = if descending: ydb_node_previous(key) else: ydb_node_next(key)
    if rc != YDB_OK: break
    let subs = key.toSeq()
    if subs.len >= 2: yield (subs[0], subs[1 .. ^1])

#----------------------------
# Field management
#----------------------------
macro fillFrom*(obj: var auto, data: JsonNode) =
  ## Iteriert über alle Felder des Objekts und sucht den passenden Key im JSON.
  let objType = obj.getTypeImpl()
  result = newStmtList()
  
  # Wir holen uns die Felder des Objekts (Typ-Definition)
  # Bei 'object of RootObj' liegen die Felder oft tiefer im AST
  let fields = if objType[2].kind == nnkRecList: objType[2] else: objType[2][1]

  for field in fields:
    let name = field[0].strVal
    let nameIdent = field[0]
    result.add quote do:
      if `data`.hasKey(`name`):
        when `obj`.`nameIdent` is int:
          `obj`.`nameIdent` = `data`[`name`].getInt()
        elif `obj`.`nameIdent` is float:
          `obj`.`nameIdent` = `data`[`name`].getFloat()
        elif `obj`.`nameIdent` is string:
          `obj`.`nameIdent` = `data`[`name`].getStr()
        elif `obj`.`nameIdent` is bool:
          `obj`.`nameIdent` = `data`[`name`].getBool()


#-----------------------------
# DB write / read
#-----------------------------

proc saveInYdb(global: string, subs: seq[string], key: string, value: string) =
  ydb_set(keyOf(global, subs, key), value)

proc loadFromYdb(global: string, subs: seq[string], key: string): string =
  ydb_get(keyOf(global, subs, key))

proc deleteFromYdb(global: string, subs: seq[string], key: string) =
  ## Delete the node at `subs` & `key` (leaves child nodes untouched).
  ydb_delete(keyOf(global, subs, key), YDB_DEL_NODE)


#-----------------------------
# Object Serialization
#-----------------------------

proc store(global: string, subs: seq[string], k: string; x: bool) =
  saveInYdb(global, subs, k, $x)
  
proc store(global: string, subs: seq[string], k: string; x: char) =
  saveInYdb(global, subs, k, $x)

proc store(global: string, subs: seq[string], k: string; x: string) =
  saveInYdb(global, subs, k, $x)
  
proc store[T: SomeNumber](global: string, subs: seq[string], k: string; x: T) =
  saveInYdb(global, subs, k, $x)

proc store[T: enum](global: string, subs: seq[string], k: string; x: T) =
  saveInYdb(global, subs, k, $ord(x))
  
proc store[S, T](global: string, subs: seq[string], k: string; x: array[S, T]) =
  {.error: "ydbser: array fields are not supported by store/load".}

proc store[T](global: string, subs: seq[string], k: string; x: seq[T] | SomeSet[T] | set[T]) =
  ## Store the elements as `global(subs..., k, 0 .. n-1)`.
  ## The previous subtree is dropped first, so a collection that became shorter
  ## leaves no stale elements behind.
  when T is object:
    # Objects are stored inline: `global(subs..., k, idx, field)`.
    var subscpy = subs
    subscpy.add k
    deleteNode(global, subscpy, YDB_DEL_TREE)   # no stale elements
    var idx = 0
    for elem in x:
      var elemSubs = subscpy
      elemSubs.add $idx
      for fn, fv in fieldPairs(elem):
        store(global, elemSubs, fn, fv)
      inc idx
  else:
    var subscpy = subs
    subscpy.add(k)
    deleteNode(global, subscpy, YDB_DEL_TREE)   # no stale elements
    var idx = 0
    for elem in x:
      nodeKey.setKeyView(global, subs)
      nodeKey.addSub(k)
      nodeKey.addSub($idx)                      # allocation-free subscript
      # Enums (incl. bool) are stored as their ordinal, everything else as `$`.
      when elem is char or elem is string or elem is SomeNumber:
        ydb_set(nodeKey, $elem)
      else:
        ydb_set(nodeKey, $ord(elem))
      inc idx

proc store[K, V](global: string, subs: seq[string], kv: string; o: (Table[K, V]|OrderedTable[K, V])) =
  {.error: "ydbser: Table fields are not supported by store/load".}

proc store[T](global: string, subs: seq[string], k: string; o: Option[T]) =
  if isSome(o):
    store(global, subs, k, get(o))

proc store[T](global: string, subs: seq[string], k: string; o: T) =
  ## Fallback for field types without a dedicated overload: embedded objects and
  ## tuples are stored *inline* below the field name, so a record is one tree
  ## (`^Customer(1, profile, customerType)`). Keeping them in a global per type
  ## (`^Profile(1, customerType)`) would make two fields of the same type - and
  ## a nested object and a top level record with the same id - overwrite
  ## each other.
  var subscpy = subs
  subscpy.add k
  for fn, fv in fieldPairs(o):
    when fv.hasCustomPragma(REF):
      when fv is seq:
        storeRef(global, subscpy, fn, fv)
      elif fv is object:
        storeRef(global, subscpy, fn, fv)
      else:
        {.error: "ydbser: {.REF.} is only supported on object and seq[object] fields".}
    else:
      store(global, subscpy, fn, fv)

proc saveObject*[T: object](subs: seq[string]; o: T, globalName: string = $typeof(T)) =
  let gbl = if globalName.startsWith("^"): globalName else: "^" & globalName
  # Drop the index entries of the old values first, then write the fields and
  # finally index the new values.
  dropIndex(gbl, subs, o)
  for fn, fv in fieldPairs(o):
    when fv.hasCustomPragma(REF):
      when fv is seq:
        storeRef(gbl, subs, fn, fv)
      elif fv is object:
        storeRef(gbl, subs, fn, fv)
      else:
        {.error: "ydbser: {.REF.} is only supported on object and seq[object] fields".}
    else:
      store(gbl, subs, fn, fv)
  addIndex(gbl, subs, o)

proc saveObject*[T: object](o: T, globalName: string = $typeof(T)) =
  ## Save `o` under the key derived from its `{.ID.}` field(s).
  saveObject(idKey(o), o, globalName)

proc saveObject*[T: object](id: string, o: T, globalName: string = $typeof(T)) =
  saveObject(@[id], o, globalName)

proc saveObject*[T: object](id: int, o: T, globalName: string = $typeof(T)) =
  saveObject(@[$id], o, globalName)


#-----------------------------
# References ({.REF.} / {.ID.})
#-----------------------------

proc storeRef[T](global: string, subs: seq[string], k: string; x: seq[T]) =
  ## Store a `{.REF.}` field: the owning record only keeps the ids of the
  ## elements (`global(subs..., k, 0) = <id>`), the elements themselves are
  ## saved as records in the global of their own type (`^<Type>(<id>, ...)`).
  var subscpy = subs
  subscpy.add k
  deleteNode(global, subscpy, YDB_DEL_TREE)   # no stale references
  var idx = 0
  for elem in x:
    let id = singleId(elem)
    saveObject(@[id], elem)                   # cascade: ^<Type>(<id>, ...)
    nodeKey.setKeyView(global, subs)
    nodeKey.addSub(k)
    nodeKey.addSub($idx)
    ydb_set(nodeKey, id)
    inc idx

proc storeRef[T: object](global: string, subs: seq[string], k: string; x: T) =
  ## Store a single `{.REF.}` field: the owning record only keeps the id
  ## (`global(subs..., k) = <id>`), the object itself is saved as a record in
  ## the global of its own type (`^<Type>(<id>, ...)`).
  let id = singleId(x)
  saveObject(@[id], x)                       # cascade: ^<Type>(<id>, ...)
  var subscpy = subs
  subscpy.add k
  deleteNode(global, subscpy, YDB_DEL_TREE)   # no stale value/children
  saveInYdb(global, subs, k, id)

proc loadReferenced[T](id: string; lazy: bool = true): T =
  ## Load the record `^<Type>(<id>)`; unlike `loadObject` a missing record is
  ## an error - a reference pointing at nothing is a data defect.
  let gbl = "^" & $typeof(T)
  if dataNode(gbl, [id]) < 10:
    raise newException(YdbError,
      "ydbser: referenced " & $typeof(T) & " '" & id & "' does not exist in " &
      gbl)
  load(gbl, @[id], result, lazy)

proc loadRef[T](global: string, subs: seq[string], k: string; x: var seq[T];
                lazy: bool = true) =
  ## Resolve the ids stored by `storeRef` back to the referenced records.
  x.setLen(0)
  var subscripts = @subs
  subscripts.add k
  subscripts.add("")
  var key = walkKey(global, subscripts)
  var sub: string
  while ydb_subscript_next(key, sub) == YDB_OK:
    let id = ydb_get(key)
    if id.len == 0: continue
    x.add loadReferenced[T](id, lazy)

proc loadRef[T: object](global: string, subs: seq[string], k: string; x: var T;
                        lazy: bool = true) =
  ## Resolve the id stored by `storeRef` back to the referenced record.
  let id = loadFromYdb(global, subs, k)
  if id.len == 0:
    x = default(T)
  else:
    x = loadReferenced[T](id, lazy)

template loadField(global: string; subs: seq[string]; fn: string;
                   fv: untyped; lazy: bool) =
  ## Load one field of an object; `{.REF, LAZY.}` fields are skipped in lazy
  ## mode and resolved when `lazy = false`.
  when fv.hasCustomPragma(REF):
    when fv.hasCustomPragma(LAZY):
      if not lazy:
        when fv is seq:
          loadRef(global, subs, fn, fv, lazy)
        elif fv is object:
          loadRef(global, subs, fn, fv, lazy)
        else:
          {.error: "ydbser: {.REF.} is only supported on object and seq[object] fields".}
    elif fv is seq:
      loadRef(global, subs, fn, fv, lazy)
    elif fv is object:
      loadRef(global, subs, fn, fv, lazy)
    else:
      {.error: "ydbser: {.REF.} is only supported on object and seq[object] fields".}
  else:
    load(global, subs, fn, fv, lazy)
#-----------------------------
# Object Deserialisation
#-----------------------------

# BOOL
proc load(global: string, subs: seq[string], k: string; x: var bool;
          lazy: bool = true) =
  let value = loadFromYdb(global, subs, k)
  if value == "true": x = true else: x = false

# CHAR
proc load(global: string, subs: seq[string], k: string; x: var char;
          lazy: bool = true) =
  let value = loadFromYdb(global, subs, k)
  if value.len > 0: x = value[0]

# STRING
proc load(global: string, subs: seq[string], k: string; x: var string;
          lazy: bool = true) =
  x = loadFromYdb(global, subs, k)

# SOME NUMBER
proc load[T: var SomeNumber](global: string, subs: seq[string], k: string;
                              x: var T; lazy: bool = true) =
  let s = loadFromYdb(global, subs, k)
  when T is SomeInteger:
    if s.len == 0:
      x = 0
    else:
      x = parseInt(s).T
  else:
    if s.len == 0:
      x = 0.0
    else:
      x = parseFloat(s).T

# ENUM
proc load[T: enum](global: string, subs: seq[string], k: string; x: var T;
                   lazy: bool = true) =
  let dbval = loadFromYdb(global, subs, k)   # a database error is not swallowed
  var value = -1
  try:
    value = parseInt(dbval)
  except ValueError:
    discard
  if value >= low(T).ord and value <= high(T).ord:
    x = T(value)
  else:
    x = low(T)
    stderr.writeLine fmt"WARN: No valid '{k}' enum value from db Global:'{global}', Subscript:'{subs}'. Using '{low(T)}' as default"

# SET
proc load[T](global: string, subs: seq[string], k: string; x: var set[T];
             lazy: bool = true) =
  x = {}                                     # the database is the source of truth
  var subscripts = @subs
  subscripts.add(k)
  subscripts.add("")
  var key = walkKey(global, subscripts)
  var sub: string
  while ydb_subscript_next(key, sub) == YDB_OK:
    let value = ydb_get(key)
    if value.len == 0: continue
    when T is char:
      x.incl(value[0])
    elif T is bool:
      x.incl(value == "true" or value == "1")
    else:
      x.incl(parseInt(value).T)

proc load[S, T](global: string, subs: seq[string], k: string;
                x: var array[S, T]; lazy: bool = true) =
  {.error: "ydbser: array fields are not supported by store/load".}

# HashSet, OrderedSet
proc load[T: var SomeSet](global: string, subs: seq[string], k: string; x: var T;
                          lazy: bool = true) =
  x.clear()
  var subscripts = @subs
  subscripts.add(k)
  subscripts.add("")
  var key = walkKey(global, subscripts)
  var sub: string
  while ydb_subscript_next(key, sub) == YDB_OK:
    x.incl(ydb_get(key))

# seq[T] | seq[T of object]
proc load[T](global: string, subs: seq[string], k: string; x: var seq[T];
             lazy: bool = true) =
  ## Elements are read in the order the database returns their subscripts
  ## (YottaDB sorts canonical numbers numerically, so `0 .. n-1` comes out in
  ## order).
  x.setLen(0)
  when T is object:
    var subscripts = @subs
    subscripts.add k
    subscripts.add("")
    var key = walkKey(global, subscripts)
    var sub: string
    while ydb_subscript_next(key, sub) == YDB_OK:
      subscripts[^1] = sub
      var t: T
      for fn, fv in fieldPairs(t):
        loadField(global, subscripts, fn, fv, lazy)
      x.add t
  elif T is string or T is SomeNumber or T is bool or T is enum:
    var subscripts = @subs
    subscripts.add(k)
    subscripts.add("")
    var key = walkKey(global, subscripts)
    var sub: string
    while ydb_subscript_next(key, sub) == YDB_OK:
      let value = ydb_get(key)
      when T is string:
        x.add value
      elif T is bool:
        x.add(value == "true" or value == "1")
      elif T is enum:
        x.add(if value.len == 0: low(T) else: T(parseInt(value)))
      elif T is SomeInteger:
        x.add(if value.len == 0: 0.T else: parseInt(value).T)
      else:
        x.add(if value.len == 0: 0.0.T else: parseFloat(value).T)
  else:
    {.error: "ydbser: seq of this element type is not supported by store/load".}

proc load[K, V](global: string, subs: seq[string], kv: string;
                o: var (Table[K, V]|OrderedTable[K, V]); lazy: bool = true) =
  {.error: "ydbser: Table fields are not supported by store/load".}

proc load[T](global: string, subs: seq[string], k: string; o: var Option[T];
             lazy: bool = true) =
  let val = loadFromYdb(global, subs, k)
  if val.len > 0:
    o = some(val)
  else:
    o = none(T)

proc load[T](global: string, subs: seq[string], k: string; o: var T;
             lazy: bool = true) =
  ## Fallback for field types without a dedicated overload (embedded objects and
  ## tuples) - mirrors `store`: the fields live inline below `k`.
  var subscpy = subs
  subscpy.add k
  for fn, fv in fieldPairs(o):
    loadField(global, subscpy, fn, fv, lazy)

proc load[T: var object](gbl: string, subs: seq[string]; o: var T;
                         lazy: bool = true) =
  for fn, fv in fieldPairs(o):
    loadField(gbl, subs, fn, fv, lazy)

proc loadObject*[T](subs: seq[string], globalName: string = $typeof(T),
                    lazy: bool = true): T =
  let gbl = if globalName.startsWith("^"): globalName else: "^" & globalName
  # An empty id would address the root of the global, not a record.
  if subs.len == 0 or subs[0] == "": return T()
  # Only descend when the record has child nodes (data = 10 or 11).
  if dataNode(gbl, subs) >= 10:
    load(gbl, subs, result, lazy)

proc loadObject*[T](id: int, globalName: string = $typeof(T),
                    lazy: bool = true): T =
  loadObject[T](@[$id], globalName, lazy)
  
proc loadObject*[T](id: string, globalName: string = $typeof(T),
                    lazy: bool = true): T =
  loadObject[T](@[id], globalName, lazy)

proc tryLoadObject*[T](subs: seq[string], globalName: string = $typeof(T),
                       lazy: bool = true): Option[T] =
  ## `loadObject`, but `none` when the record does not exist (or `subs` is
  ## empty). Useful for index lookups, which may point at deleted records.
  let gbl = if globalName.startsWith("^"): globalName else: "^" & globalName
  if subs.len == 0 or subs[0] == "": return none(T)
  if dataNode(gbl, subs) >= 10: some(loadObject[T](subs, globalName, lazy)) else: none(T)


#----------------------
# Delete Object
#----------------------

proc delete(global: string, subs: seq[string], k: string; x: bool) =
  deleteFromYdb(global, subs, k)

proc delete(global: string, subs: seq[string], k: string; x: char) =
  deleteFromYdb(global, subs, k)

proc delete(global: string, subs: seq[string], k: string; x: string) =
  deleteFromYdb(global, subs, k)

proc delete[T: SomeNumber](global: string, subs: seq[string], k: string; x: T) =
  deleteFromYdb(global, subs, k)

proc delete[T: enum](global: string, subs: seq[string], k: string; x: T) =
  deleteFromYdb(global, subs, k)

proc delete[S, T](global: string, subs: seq[string], k: string; x: array[S, T]) =
  {.error: "ydbser: array fields are not supported by store/load".}

proc delete[T](global: string, subs: seq[string], k: string; x: seq[T] | SomeSet[T] | set[T]) =
  # Values and elements (incl. the fields of `seq[object]` elements) all live
  # below subs & k -> one tree delete.
  var subscpy = subs
  subscpy.add k
  deleteNode(global, subscpy, YDB_DEL_TREE)

proc delete[K, V](global: string, subs: seq[string], kv: string; o: (Table[K, V]|OrderedTable[K, V])) =
  {.error: "ydbser: Table fields are not supported by store/load".}

proc delete[T](global: string, subs: seq[string], k: string; o: Option[T]) =
  deleteFromYdb(global, subs, k)

proc delete[T](global: string, subs: seq[string], k: string; o: T) =
  ## Fallback for embedded objects and tuples - mirrors `store`.
  var subscpy = subs
  subscpy.add k
  for fn, fv in fieldPairs(o):
    when fv.hasCustomPragma(REF):
      var refSubs = subscpy
      refSubs.add fn
      deleteNode(global, refSubs, YDB_DEL_TREE)
    else:
      delete(global, subscpy, fn, fv)


proc deleteObject*[T](subs: seq[string], globalName: string = $typeof(T)) =
  let gbl = if globalName.startsWith("^"): globalName else: "^" & globalName
  # A record is one tree, so the tree delete also removes embedded objects and
  # seq[object] elements. The index entries are keyed by the field values that
  # are still stored in the database, so `dropIndex` has to run first. A
  # default value is enough for the `{.INDEX.}` pragmas, which means a record
  # whose references are already missing can still be deleted.
  var obj: T
  dropIndex(gbl, subs, obj)
  deleteNode(gbl, subs, YDB_DEL_TREE)

proc deleteObject*[T: object](o: T, globalName: string = $typeof(T)) =
  ## Delete the record of `o`, using the key derived from its `{.ID.}` field(s).
  deleteObject[T](idKey(o), globalName)

proc deleteObject*[T](id: int) =
  deleteObject[T](@[$id])

proc deleteObject*[T](id: string) =
  deleteObject[T](@[id])

