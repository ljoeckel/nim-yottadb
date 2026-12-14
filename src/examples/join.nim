import yottadb
type
    User = object
        id: int
        name: string
        city: string

    Order = object
        order_id: int
        user_id {.INDEX: "order_id".}: int   # indexed as ^%OrderUSERID
        item: string

proc newUser(id: int, name: string, city: string): User =
    User(id: id, name: name, city: city)
proc newOrder(order_id: int, user_id: int, item: string): Order =
    Order(order_id: order_id, user_id: user_id, item: item)

saveObject(1, newUser(1, "Lothar Joeckel", "Hamburg"))
saveObject(2, newUser(2, "Sebastian Hoffmann", "Berlin"))
saveObject(3, newUser(3, "Hans Müller", "Berlin"))
saveObject(4, newUser(4, "Dietmar Schönberg", "Hamburg"))
saveObject(5, newUser(5, "Karl Heinz", "Frankfurt"))

saveObject(1, newOrder(1, 1, "Laptop"))
saveObject(2, newOrder(2, 1, "Laptop Case"))
saveObject(3, newOrder(3, 2, "Genius Mouse"))
saveObject(4, newOrder(4, 3, "HDD 1TB"))
saveObject(5, newOrder(5, 3, "HDD 8TB"))
saveObject(6, newOrder(6, 4, "HDD 1TB"))
saveObject(99, newOrder(99, 99, "Orderd by unknown customer"))

echo "-- all customers --"
for user in select(User):
    echo "  ", user

echo "-- all orders --"
for order in select(Order):
    echo "  ", order

#SELECT user.name, order.item FROM user INNER JOIN order ON user.id = order.user_id
echo "-- inner join"
for (user, order) in select(User).join(Order, id == user_id):
    echo "  ", user.name, " buys ", order.item

echo "-- inner join by city"
for (user, order) in select(User).join(Order, id == user_id):
    echo "  ", user.name, " buys ", order.item

echo "-- customers by City --"
for user in select(User).groupBy(city, n = count()):
    echo "  ", user

echo "-- only Berlin customers"
for (user, order) in select(User).where(city == "Berlin").join(Order, id == user_id):
    echo "  ", user.name, " buys ", order.item

echo "-- orders per customer"
for user in select(User):
    echo "  ", user.name, ": ",
         select(Order).where(user_id == user.id).count, " orders"

echo "-- join inner --"
#for (user, order) in select(User).join(Order, id == user_id):
for (user, order) in select(User).join(Order, user.id == order.user_id):
    echo "  ", user.id, " ", user.name, " buys ", order.order_id, " ", order.item


echo "-- join left --"
for (user, order) in select(User).leftJoin(Order, id == user_id):
    if order.isSome:
        echo "  ", user.id, " ", user.name, " buys ", order.get().order_id, " ", order.get().item
    else:
        echo "  ", user.id, " ", user.name, " has no orders"

echo "-- right join --"
for (user, order) in select(User).rightJoin(Order, id == user_id):
    if user.isSome:
        echo "  ", user.get().id, " ", user.get().name, " buys ", order.order_id, " ", order.item
    else:
        echo "  ? unknown customer buys ", order.order_id, " ", order.item

echo "-- full join --"
for (user, order) in select(User).fullJoin(Order, id == user_id):
    if user.isSome and order.isSome:
        echo "  ", user.get().id, " ", user.get().name, " buys ",
             order.get().order_id, " ", order.get().item
    elif user.isSome:
        echo "  ", user.get().id, " ", user.get().name, " has no orders"
    else:
        echo "  ? unknown customer buys ", order.get().order_id, " ",
             order.get().item
