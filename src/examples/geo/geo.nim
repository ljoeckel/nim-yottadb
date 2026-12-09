import yottadb
import std/[parsecsv, streams, strutils]

type City = object
    lat: float
    lng: float
    population: int
    city: string
    city_ascii: string
    country: string
    iso2: string
    iso3: string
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

    let stream = newFileStream("worldcities.csv", fmRead)
    if stream == nil: quit("Could not open worldcities.csv")

    var parser: CsvParser
    open(parser, stream, "worldcities.csv")
    readHeaderRow(parser) # Optional: loads column names into parser.headers

    while readRow(parser):
        let rows = parser.row
        echo rows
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
        saveObject[City](id, city)


proc getCity(country: string, city: string): City =
    let id = @[country, city]
    loadObject[City](id)


if isMainModule:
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
