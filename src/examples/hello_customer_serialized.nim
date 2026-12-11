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


proc setup() =
  Kill: ^Customer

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

proc list() =
    for k,v in QueryItr ^Customer.kv:
        echo k, "=", v

proc load(id: int): Customer =
    loadObject[Customer](id)

if isMainModule:
    setup()

    addCustomer(4711)
    let customer = load(4711)
    echo "customer=", customer

    list()
