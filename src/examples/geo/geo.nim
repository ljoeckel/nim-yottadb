import yottadb
import std/[parsecsv, streams, strutils]
import std/[os, posix, math]

type City = object
    lat: float
    lng: float
    population: int
    city {.INDEX: "id".}: string
    city_ascii: string
    country: string
    iso2: string
    iso3 {.INDEX: "id".}: string
    admin_name: string
    capital: string
    id: string

func getFloat(s: string): float =
    try: result = parseFloat(s)
    except: result = 0.0

func getInt(s: string): int =
    try: result = parseInt(s)
    except: result = 0


proc setupCities() =
    if (Order ^City) != "": return  # setup on demand
    var worldCities = "worldcities.csv"
    if not fileExists(worldCities):
        worldCities = "./src/examples/geo/worldcities.csv"

    let stream = newFileStream(worldCities, fmRead)
    if stream == nil: quit("Could not open " & worldCities)

    var parser: CsvParser
    open(parser, stream, worldCities)
    readHeaderRow(parser) # Optional: loads column names into parser.headers

    while readRow(parser):
        let rows = parser.row
        let city = City(
            city: rows[0],
            city_ascii: rows[1],
            lat: getFloat(rows[2]),
            lng: getFloat(rows[3]),
            country: rows[4],
            iso2: rows[5],
            iso3: rows[6],
            admin_name: rows[7],
            capital: rows[8],
            population: getFloat(rows[9]).int,
            id: rows[10]
        )    
        let id = @[city.iso3, city.city]
        saveObject(id, city)


proc getCity(country: string, city: string): City =
    let id = @[country, city]
    loadObject[City](id)


if isMainModule:
    Kill ^City
    setupCities()

    for country in OrderItr ^City:
      for numberOfCities in OrderItr ^City(country).count:
        echo country, " Cities: ", numberOfCities

    # `from -> to` is an inclusive subscript range. Keys are compared in
    # YottaDB collation, so "H" is the first key after every "G..." name.
    echo "All countries in range CH..DEU"
    for country in OrderItr ^City("CRI".."DEU"):
        echo country
        # Both '..' and '->' may be used
        for city in OrderItr ^City(country, "X"->"Zz"):
            echo "  ", city

    # `rx".."` filters the walked keys with a regular expression. A literal
    # subscript addresses the node, so the cities of DEU are walked.
    echo "Cities of DEU matching /(hausen|bad|tal|furt)$/"
    for city in OrderItr ^City("DEU", rx"(hausen|bad|tal|furt)$"):
        echo "  ", city

    for cnt in OrderItr ^City("DEU").count:
        echo "Have ", cnt, " cities in DEU"
    
    echo "In Range Im->Isz"
    for city in OrderItr ^City("DEU", "Im" -> "Isz"):
        echo "  ", city

    echo "In Range Im->Isz, rx'(heim|Süd|burg)$'"
    for city in OrderItr ^City("DEU", "Im" -> "Isz", rx"(heim|Süd|burg)$"):
        echo "  ", city

    for c in select(City, keyDepth = 2).where(iso3 == "DEU").where(city > "Z").where(city < "a").orderBy(city).limit(10):
        echo c.iso3, " ", c.city

    for c in select(City, keyDepth = 2).where(city like "%ade%" and iso3 like "D%").orderBy(city):
        echo c.iso3, " ", c.city        

    for c in select(City, keyDepth = 2).where(iso3 == "DEU"): #.orderByDesc(population):
        echo c.iso3," ", c.population
    for c in select(City, keyDepth = 2):
        echo c.iso3," ", c.city, " ", c.population        

    for c in select(City, keyDepth = 2).where(iso3 == "DEU" or iso3 = "CHE"):
        echo c.iso3," ", c.population

    for r in select(City, keyDepth = 2).groupBy(iso3, sum(population)):
        echo r.iso3," ", r.population    # total population per country

    for r in select(City, keyDepth = 2).groupBy(iso3, total = sum(population),
                                                cities = count(),
                                                biggest = max(population),
                                                mean = avg(population)):
        echo r.iso3," total population:", r.total, " # cities:", r.cities,
             " biggest:", r.biggest, " mean:", r.mean
    

    for r in select(City, keyDepth = 2).groupBy(iso3, admin_name, sum(population)):
        echo r.iso3," ", r.admin_name, " ", r.population

    for r in select(City, keyDepth = 2).where(iso3 == "DEU").groupBy(iso3, admin_name, sum(population)):
        echo r.iso3," ", r.admin_name, " ", r.population

    var total = 0
    for r in select(City, keyDepth = 2).where(iso3 == "DEU").groupBy(iso3, admin_name, sum(population)):
        echo r.iso3," ", r.admin_name, " ", r.population
        inc(total, r.population)
    echo "Total population=", total

    # Subquery
    # sum(population) = for country
    for country in select(City, keyDepth = 2).groupBy(iso3, sum(population)):
        # sum(population) = for admin_name
        for r in select(City, keyDepth = 2).where(iso3 == country.iso3).groupBy(iso3, admin_name, city, sum(population)):
            echo r
        echo country

    for r in select(City, keyDepth = 2).where(iso3 == "DEU").groupBy(iso3, admin_name, sum(population), cities = count()):
        echo r.iso3," ", r.admin_name, ", #of cities:", r.cities, " population:", r.population


