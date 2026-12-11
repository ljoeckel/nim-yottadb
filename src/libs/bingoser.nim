import macros, strutils, strformat, options, tables, sets, json
import ydbimpl
import ydbtypes
import libs/libydb

# Public API
proc deleteObject*[T](subs: seq[string]);
proc saveObject*[T: object](subs: seq[string]; o: T, globalName: string = $typeof(T));
proc loadObject*[T](subs: seq[string], globalName: string = $typeof(T)): T;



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
proc store[T: tuple](global: string, subs: seq[string], k: string; o: T);
proc store[T](global: string, subs: seq[string], k: string; o: T);
proc store[T: object](subs: seq[string]; o: T);

proc load(global: string, subs: seq[string], k: string; x: var bool);
proc load(global: string, subs: seq[string], k: string; x: var char);
proc load(global: string, subs: seq[string], k: string; x: var string);
proc load[T: var SomeNumber](global: string, subs: seq[string], k: string; x: var T);
proc load[T: enum](global: string, subs: seq[string], k: string; x: var T);
proc load[T](global: string, subs: seq[string], k: string; x: var set[T]);
proc load[S, T](global: string, subs: seq[string], k: string; x: var array[S, T]);
proc load[T: var SomeSet](global: string, subs: seq[string], k: string; x: var T );
proc load[T](global: string, subs: seq[string], k: string; x: var seq[T] );
proc load[K, V](global: string, subs: seq[string], kv: string; o: var (Table[K, V]|OrderedTable[K, V]));
proc load[T](global: string, subs: seq[string], k: string; o: var Option[T]);
proc load[T: var tuple](global: string, subs: seq[string], k: string; o: var T);
proc load[T](global: string, subs: seq[string], k: string; o: var T);
proc load[T: var object](gbl: string, subs: seq[string]; o: var T);

proc delete(global: string, subs: seq[string], k: string; x: bool);
proc delete(global: string, subs: seq[string], k: string; x: char);
proc delete(global: string, subs: seq[string], k: string; x: string);
proc delete[T: SomeNumber](global: string, subs: seq[string], k: string; x: T);
proc delete[T: enum](global: string, subs: seq[string], k: string; x: T);
proc delete[S, T](global: string, subs: seq[string], k: string; x: array[S, T]);
proc delete[T](global: string, subs: seq[string], k: string; x: seq[T] | SomeSet[T] | set[T]);
proc delete[K, V](global: string, subs: seq[string], kv: string; o: (Table[K, V]|OrderedTable[K, V]));
proc delete[T](global: string, subs: seq[string], k: string; o: Option[T]);
proc delete[T: tuple](global: string, subs: seq[string], k: string; o: T);
proc delete[T](global: string, subs: seq[string], k: string; o: T);
proc delete[T: object](subs: seq[string]; o: T);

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

proc getNode(name: string, subs: openArray[string]): string =
  ydb_get(keyOf(name, subs))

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
## `^<Table>NAME(value, id)` up to date on save/delete.

type
  IndexEntry = object
    field: string        # indexed field, e.g. "name"
    idField: string      # field holding the record id, e.g. "id"
    indexGlobal: string  # e.g. "^CustomerNAME"

proc indexEntries[T](global: string, o: T): seq[IndexEntry] =
  ## The index globals maintained for `T`, derived from the `{.INDEX: "id".}`
  ## pragmas. `fieldPairs` needs a value, but the pragma values are static.
  let table = if global.startsWith("^"): global[1 .. ^1] else: global
  for name, value in fieldPairs(o):
    when value.hasCustomPragma(INDEX):
      result.add IndexEntry(field: name,
                            idField: value.getCustomPragmaVal(INDEX),
                            indexGlobal: "^" & table & toUpper(name))

proc idValue[T](o: T, idField: string): string =
  ## The record id, i.e. the value of the field named `idField`.
  for name, value in fieldPairs(o):
    if name == idField:
      when value is Option[string]:
        return (if value.isSome: value.get() else: "")
      elif value is string:
        return value
      elif value is SomeNumber or value is enum:
        return $value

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
    let id = idValue(o, e.idField)
    for old in storedValues(global, subs, e.field):
      deleteNode(e.indexGlobal, [old, id], YDB_DEL_NODE)

proc addIndex[T](global: string, subs: openArray[string], o: T) =
  ## Create the index entries for the values in `o`.
  for e in indexEntries(global, o):
    let id = idValue(o, e.idField)
    for name, value in fieldPairs(o):
      if name == e.field:
        when value is seq[string]:
          for v in value:
            if v.len > 0: setNode(e.indexGlobal, [v, id], "")
        elif value is Option[string]:
          if value.isSome: setNode(e.indexGlobal, [value.get(), id], "")
        elif value is string:
          if value.len > 0: setNode(e.indexGlobal, [value, id], "")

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
  {.error: "bingoser: array fields are not supported by store/load".}

proc store[T](global: string, subs: seq[string], k: string; x: seq[T] | SomeSet[T] | set[T]) =
  ## Store the elements as `global(subs..., k, 0 .. n-1)`.
  ## The previous subtree is dropped first, so a collection that became shorter
  ## leaves no stale elements behind.
  when T is object:
    # seq[object] is stored as `^T(subs..., idx)` - same layout as before.
    var subscpy = subs
    for idx, elem in x:
      subscpy.add($idx)
      store(subscpy, elem)
      subscpy.setLen(subscpy.len - 1)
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
  {.error: "bingoser: Table fields are not supported by store/load".}

proc store[T](global: string, subs: seq[string], k: string; o: Option[T]) =
  if isSome(o):
    store(global, subs, k, get(o))

proc store[T: tuple](global: string, subs: seq[string], k: string; o: T) =
  for fn, fv in fieldPairs(o):
    store(global, subs, fn, fv)

# Fallback for field types without a dedicated overload (e.g. nested tuples).
proc store[T](global: string, subs: seq[string], k: string; o: T) =
  let gbl = "^" & $T
  for fn, fv in fieldPairs(o):
    store(gbl, subs, fn, fv)

proc store[T: object](subs: seq[string]; o: T) =
  ## `saveObject` without an explicit global name (used for nested objects).
  saveObject(subs, o)

proc saveObject*[T: object](subs: seq[string]; o: T, globalName: string = $typeof(T)) =
  let gbl = if globalName.startsWith("^"): globalName else: "^" & globalName
  # Drop the index entries of the old values first, then write the fields and
  # finally index the new values.
  dropIndex(gbl, subs, o)
  for fn, fv in fieldPairs(o):
    store(gbl, subs, fn, fv)
  addIndex(gbl, subs, o)

proc saveObject*[T: object](id: string, o: T, globalName: string = $typeof(T)) =
  saveObject(@[id], o, globalName)

proc saveObject*[T: object](id: int, o: T, globalName: string = $typeof(T)) =
  saveObject(@[$id], o, globalName)
  


#-----------------------------
# Object Deserialisation
#-----------------------------

# BOOL
proc load(global: string, subs: seq[string], k: string; x: var bool) =
  let value = loadFromYdb(global, subs, k)
  if value == "true": x = true else: x = false

# CHAR
proc load(global: string, subs: seq[string], k: string; x: var char) =
  let value = loadFromYdb(global, subs, k)
  if value.len > 0: x = value[0]

# STRING
proc load(global: string, subs: seq[string], k: string; x: var string) =
  x = loadFromYdb(global, subs, k)

# SOME NUMBER
proc load[T: var SomeNumber](global: string, subs: seq[string], k: string; x: var T) =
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
proc load[T: enum](global: string, subs: seq[string], k: string; x: var T) =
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
proc load[T](global: string, subs: seq[string], k: string; x: var set[T]) =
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

proc load[S, T](global: string, subs: seq[string], k: string; x: var array[S, T]) =
  {.error: "bingoser: array fields are not supported by store/load".}

# HashSet, OrderedSet
proc load[T: var SomeSet](global: string, subs: seq[string], k: string; x: var T ) =
  x.clear()
  var subscripts = @subs
  subscripts.add(k)
  subscripts.add("")
  var key = walkKey(global, subscripts)
  var sub: string
  while ydb_subscript_next(key, sub) == YDB_OK:
    x.incl(ydb_get(key))

# seq[T] | seq[T of object]
proc load[T](global: string, subs: seq[string], k: string; x: var seq[T] ) =
  ## Elements are read in the order the database returns their subscripts
  ## (YottaDB sorts canonical numbers numerically, so `0 .. n-1` comes out in
  ## order).
  x.setLen(0)
  when T is object:
    let gbl = "^" & $T
    var subscripts = @subs
    subscripts.add("")
    var key = walkKey(gbl, subscripts)
    var sub: string
    while ydb_subscript_next(key, sub) == YDB_OK:
      subscripts[^1] = sub
      var t: T
      load(gbl, subscripts, t)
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
    {.error: "bingoser: seq of this element type is not supported by store/load".}

proc load[K, V](global: string, subs: seq[string], kv: string; o: var (Table[K, V]|OrderedTable[K, V])) =
  {.error: "bingoser: Table fields are not supported by store/load".}

proc load[T](global: string, subs: seq[string], k: string; o: var Option[T]) =
  let val = loadFromYdb(global, subs, k)
  if val.len > 0:
    o = some(val)
  else:
    o = none(T)

proc load[T: var tuple](global: string, subs: seq[string], k: string; o: var T) =
  for fn, fv in fieldPairs(o):
    load(global, subs, fn, fv)

proc load[T](global: string, subs: seq[string], k: string; o: var T) =
  for fn, fv in fieldPairs(o):
      var gbl = "^" & $T
      load(gbl, subs, fn, fv)

proc load[T: var object](gbl: string, subs: seq[string]; o: var T) =
  for fn, fv in fieldPairs(o):
    load(gbl, subs, fn, fv)

proc loadObject*[T](subs: seq[string], globalName: string = $typeof(T)): T =
  let gbl = if globalName.startsWith("^"): globalName else: "^" & globalName
  # An empty id would address the root of the global, not a record.
  if subs.len == 0 or subs[0] == "": return T()
  # Only descend when the record has child nodes (data = 10 or 11).
  if dataNode(gbl, subs) >= 10:
    load(gbl, subs, result)

proc loadObject*[T](id: int, globalName: string = $typeof(T)): T =
  loadObject[T](@[$id], globalName)
  
proc loadObject*[T](id: string, globalName: string = $typeof(T)): T =
  loadObject[T](@[id], globalName)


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
  {.error: "bingoser: array fields are not supported by store/load".}

proc delete[T](global: string, subs: seq[string], k: string; x: seq[T] | SomeSet[T] | set[T]) =
  when T is object:
    # seq[object] children live in their own global (`^T`) under subs & idx, so
    # scan the existing children and drop each subtree.
    let gbl = "^" & $T
    var subscripts = @subs
    subscripts.add("")
    var key = walkKey(gbl, subscripts)
    var keys: seq[string]
    var sub: string
    while ydb_subscript_next(key, sub) == YDB_OK:
      keys.add sub
    for sub in keys:
      var childsubs = @subs
      childsubs.add(sub)
      deleteNode(gbl, childsubs, YDB_DEL_TREE)
  else:
    # Elements live under subs & k & idx -> drop the whole subtree.
    var subscpy = subs
    subscpy.add(k)
    deleteNode(global, subscpy, YDB_DEL_TREE)

proc delete[K, V](global: string, subs: seq[string], kv: string; o: (Table[K, V]|OrderedTable[K, V])) =
  {.error: "bingoser: Table fields are not supported by store/load".}

proc delete[T](global: string, subs: seq[string], k: string; o: Option[T]) =
  deleteFromYdb(global, subs, k)

proc delete[T: tuple](global: string, subs: seq[string], k: string; o: T) =
  for fn, fv in fieldPairs(o):
    delete(global, subs, fn, fv)

proc delete[T](global: string, subs: seq[string], k: string; o: T) =
  let gbl = "^" & $T
  for fn, fv in fieldPairs(o):
    delete(gbl, subs, fn, fv)

proc delete[T: object](subs: seq[string]; o: T) =
  let gbl = "^" & $typeof(o)
  dropIndex(gbl, subs, o)      # needs the values that are still in the database
  for fn, fv in fieldPairs(o):
    delete(gbl, subs, fn, fv)


proc deleteObject*[T](subs: seq[string]) =
  let gbl = "^" & $T
  # load the record to update the indexes and to know the child objects
  var obj:T
  load(gbl, subs, obj)
  # Recursive scan: updates the indexes and removes the fields / child objects
  delete(subs, obj)
  # Drop any remaining nodes of the primary global (e.g. nodes not part of the type)
  deleteNode(gbl, subs, YDB_DEL_TREE)

proc deleteObject*[T](id: int) =
  deleteObject[T](@[$id])

proc deleteObject*[T](id: string) =
  deleteObject[T](@[id])

