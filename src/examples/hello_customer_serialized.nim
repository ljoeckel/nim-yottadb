import yottadb

type 
    PhoneType = enum 
        Mobile
        Network
        Satelite

    Phone = object
        phoneType: PhoneType
        number: string

    Profile = object
        customerType: int 
        serviceLevel: int

    Address = object
        street: string
        zip: int
        city: string

    Customer = object
        id: int
        name: string
        email: string
        phones: seq[Phone]
        profile: Profile
        home: Address
        work: Address
        delivery: Address



proc addCustomer(id: int) =
  var home = Address(street: "Gartenweg 1", zip: 1234, city: "Luzern")
  var work = Address(street: "SBB Place 1", zip: 4563, city: "Bern")
  var delivery = Address(street: "Ringweg 3", zip: 44433, city: "Aarau")
  var phones: seq[Phone]
  phones.add(Phone(phoneType: Satelite, number: "001 223 221 211"))
  phones.add(Phone(phoneType: Mobile, number: "+41 76 433 99 87"))
  phones.add(Phone(phoneType: Mobile, number: "+43 77 234 90 23"))
  var profile = Profile(customerType: 1, serviceLevel: 2)
  var cust = Customer(
    id: id, name: "Lothar Joeckel",
    email: "lothar.joeckel@gmail.com",
    home: home, 
    work: work, 
    delivery: delivery, 
    profile: profile,
    phones: phones
    )
  saveObject(cust.id, cust)

proc addCustomer2(id: int) =
  var home = Address(street: "C/ dels Olivers 6", zip: 3260, city: "Gata de Gorgos")
  var work = Address()
  var delivery = Address(street: "C/ dels Xops 30", zip: 3260, city: "Gata de Gorgos")
  var phones: seq[Phone]
  phones.add(Phone(phoneType: Mobile, number: "+43 46 633 29 17"))
  var profile = Profile(customerType: 1, serviceLevel: 2)
  var cust = Customer(
    id: id, name: "Martina Joeckel",
    email: "Martina.joeckel@gmail.com",
    home: home, 
    work: work, 
    delivery: delivery, 
    profile: profile,
    phones: phones
    )
  saveObject(cust.id, cust)


if isMainModule:
    Kill: ^Customer

    addCustomer(4711)
    addCustomer2(815)

    for c in select(Customer, keyDepth = 1):
        echo c

    echo "----------"

    for c in select(Customer, keyDepth = 1).where(email like "%tina%"):
        echo c

    echo "----------"

    for c in select(Customer, keyDepth = 1).where(home.city == "Gata de Gorgos"):
        echo c

