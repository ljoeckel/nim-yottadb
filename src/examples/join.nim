import yottadb
type
    User = object
        id: int
        name: string
        city:

    Order = object
        order_id: int
        user_id: int
        item: string

proc newUser(id: int, name: string, city: string): User =
    User(id: id, name: name, city: city)
proc newOrder(order_id: int, user_id: int, item: string): Order =
    Order(order_id: order_id, user_id: user_id, item: item)