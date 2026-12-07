import yottadb
import ydbutils
import std/[parsecsv, streams]


proc loadCities() =
    Kill ^City
    var stream = newFileStream("worldcities.csv", fmRead)
    if stream == nil: quit("Could not open worldcities.csv")

    var parser: CsvParser
    open(parser, stream, "worldcities.csv")
    readHeaderRow(parser) # Optional: loads column names into parser.headers

    type City = object
        city, city_ascii, lat, lng, country, iso2, iso3, admin_name, capital, population, id: string

    while readRow(parser):
        let rows = parser.row
        let city = City(
            city: rows[0],
            city_ascii: rows[1],
            lat: rows[2],
            lng: rows[3],
            country: rows[4],
            iso2: rows[5],
            iso3: rows[6],
            admin_name: rows[7],
            capital: rows[8],
            population: rows[9],
            id: rows[10]
        )    
        let id = @[city.iso3, city.city]
        saveObject[City](id, city)


loadCities()


for country in OrderItr ^City:
  echo "All cities for Country=", country
  for city in OrderItr ^City(country):
    echo "  city=", city
  echo "All cities for Country ", country, " starting from M"
  for city in OrderItr ^City(country, "M"):
    echo "  city=", city

echo "Countries starting with U"
for country in OrderItr ^City("Z"):
    echo "20 Country=", country  

let stats = countGlobalDetail("^City")
echo "stats=", stats