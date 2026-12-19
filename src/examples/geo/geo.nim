import yottadb
import ydbutils
import std/[parsecsv, streams, strutils, strformat]
import std/[os, posix, math]

type
    #country,iso_code,poi_name,category,latitude,longitude
    POI = object
        id {.ID.}: int
        country: string
        city: string
        iso3: string
        poi_name {.INDEX: "id".}: string
        category: seq[string]
        #pos {.INDEX: "id".}: GeoPoint
        pos: GeoPoint

    City = object
        id {.ID.} : string
        iso3 {.INDEX: "id".}: string
        city {.INDEX: "id".}: string
        pos: GeoPoint
        population: int
        city_ascii: string
        country: string
        iso2: string
        admin_name: string
        capital: string
        #pois {.REF.}: seq[POI]
        #poi {.REF, LAZY.}: POI
        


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
        let id = Increment ^CNT("poi")
        let poi = POI(
            id: id,
            poi_name: fmt"Some POI {id}",
            category: @["Sehenswürdigkeit", "HotSpot"]
        )  

        let rows = parser.row
        let city = City(
            city: rows[0],
            city_ascii: rows[1],
            pos: initGeoPoint(getFloat(rows[2]), getFloat(rows[3])),
            country: rows[4],
            iso2: rows[5],
            iso3: rows[6],
            admin_name: rows[7],
            capital: rows[8],
            population: getFloat(rows[9]).int,
            id: rows[10],
            #pois: @[poi],
            #poi: poi
        )    

        #let id = @[city.iso3, city.city]
        #saveObject(id, city)
        saveObject(city)

proc setupPoi() =
    var csv = "poi.csv"
    if not fileExists(csv):
        csv = "./src/examples/geo/poi.csv"
    let stream = newFileStream(csv, fmRead)
    if stream == nil: quit("Could not open " & csv)
    var parser: CsvParser
    open(parser, stream, csv)
    readHeaderRow(parser) # Optional: loads column names into parser.headers

    while readRow(parser):
        let rows = parser.row
        let poi = POI(
            id: Increment ^CNT("poi"),
            country: rows[0],
            iso3: rows[1],
            city: rows[2],
            poi_name: rows[3],
            category: @[rows[4]],
            pos: initGeoPoint(getFloat(rows[5]), getFloat(rows[6])),
        )  

        #let id = @[poi.id]
        #saveObject(poi.id, poi)
        saveObject(poi)



proc getCity(country: string, city: string): City =
    let id = @[country, city]
    loadObject[City](id)


if isMainModule:
    Kill: 
        ^City
        ^POI
        ^%CityISO3
        ^%CityCITY
        ^%POIPOINAME
        ^%POIISO3
        ^%POICATEGORY
        ^CNT("poi")
    setupCities()
    setupPoi()

    # for country in OrderItr ^City:
    #   for numberOfCities in OrderItr ^City(country).count:
    #     echo country, " Cities: ", numberOfCities

    # # `from -> to` is an inclusive subscript range. Keys are compared in
    # # YottaDB collation, so "H" is the first key after every "G..." name.
    # echo "All countries in range CH..DEU"
    # for country in OrderItr ^City("CRI".."DEU"):
    #     echo country
    #     # Both '..' and '->' may be used
    #     for city in OrderItr ^City(country, "X"->"Zz"):
    #         echo "  ", city

    # # `rx".."` filters the walked keys with a regular expression. A literal
    # # subscript addresses the node, so the cities of DEU are walked.
    # echo "Cities of DEU matching /(hausen|bad|tal|furt)$/"
    # for city in OrderItr ^City("DEU", rx"(hausen|bad|tal|furt)$"):
    #     echo "  ", city

    # for cnt in OrderItr ^City("DEU").count:
    #     echo "Have ", cnt, " cities in DEU"
    
    # echo "In Range Im->Isz"
    # for city in OrderItr ^City("DEU", "Im" -> "Isz"):
    #     echo "  ", city

    # echo "In Range Im->Isz, rx'(heim|Süd|burg)$'"
    # for city in OrderItr ^City("DEU", "Im" -> "Isz", rx"(heim|Süd|burg)$"):
    #     echo "  ", city

    # for c in select(City, keyDepth = 2).where(iso3 == "DEU").where(city > "Z").where(city < "a").orderBy(city).limit(10):
    #     echo c.iso3, " ", c.city

    # for c in select(City, keyDepth = 2).where(city like "%ade%" and iso3 like "D%").orderBy(city):
    #     echo c.iso3, " ", c.city        

    # for c in select(City, keyDepth = 2).where(iso3 == "DEU"): #.orderByDesc(population):
    #     echo c.iso3," ", c.population
    # for c in select(City, keyDepth = 2):
    #     echo c.iso3," ", c.city, " ", c.population        

    # for c in select(City, keyDepth = 2).where(iso3 == "DEU" or iso3 = "CHE"):
    #     echo c.iso3," ", c.population

    # for r in select(City, keyDepth = 2).groupBy(iso3, sum(population)):
    #     echo r.iso3," ", r.population    # total population per country

    # for r in select(City, keyDepth = 2).groupBy(iso3, total = sum(population),
    #                                             cities = count(),
    #                                             biggest = max(population),
    #                                             mean = avg(population)):
    #     echo r.iso3," total population:", r.total, " # cities:", r.cities,
    #          " biggest:", r.biggest, " mean:", r.mean
    

    # for r in select(City, keyDepth = 2).groupBy(iso3, admin_name, sum(population)):
    #     echo r.iso3," ", r.admin_name, " ", r.population

    # for r in select(City, keyDepth = 2).where(iso3 == "DEU").groupBy(iso3, admin_name, sum(population)):
    #     echo r.iso3," ", r.admin_name, " ", r.population

    var total = 0
    for r in select(City, keyDepth = 2).where(iso3 == "DEU").groupBy(iso3, admin_name, sum(population)):
        #echo r.iso3," ", r.admin_name, " ", r.population
        echo r
        inc(total, r.population)
    echo "Total population=", total

    # # Subquery
    # # sum(population) = for country
    # for country in select(City, keyDepth = 2).groupBy(iso3, sum(population)):
    #     # sum(population) = for admin_name
    #     for r in select(City, keyDepth = 2).where(iso3 == country.iso3).groupBy(iso3, admin_name, city, sum(population)):
    #         echo r
    #     echo country

    for r in select(City).where(iso3 == "DEU").groupBy(iso3, admin_name, sum(population), cities = count()):
        #echo r.iso3," ", r.admin_name, " ", r.city, ", #of cities:", r.cities, " population:", r.population
        echo r

    #for r in select(City, keyDepth = 2).where(iso3 == "DEU").groupBy(iso3, admin_name, sum(population), cities = count()):
    #    echo r.iso3," ", r.admin_name, ", #of cities:", r.cities, " population:", r.population


    #for r in select(City, keyDepth = 2).where(iso3 == "DEU"):
    #    echo r

    # Find city names that are used more than once
    for r in select(City).where(iso3 = "USA").groupBy(city, cnt = count()).having(cnt > 6):
        echo r

    let rows = select(City).where(iso3 = "USA").groupBy(city, cnt = count()).having(cnt > 6)
    echo rows

    #for (city, poi) in select(City).where(city == "Frankfurt").join(POI, city.poi == poi.id):
    #    echo poi

    #for (city, poi) in select(City).join(POI, city.poi == poi.id):
    #    echo city.city, " ", poi.poi_name

    #for (c, p) in select(City).join(POI, c.poi == p.id):
    #    echo c.city, " ", p.poi_name

    let frankfurt = initGeoPoint(50.1106, 8.6822)
    for c in select(City).where(iso3 == "DEU" and withinRadius(pos, frankfurt, 50.0))
                       .orderBy(city).limit(50):
        echo c.city, " ", distanceKm(c.pos, frankfurt)

    echo "-- select(POI).where(withinRadius(pos, frankfurt, 500.0) --"
    for c in select(POI).where(withinRadius(pos, frankfurt, 500.0)):
        echo c.city, " ", distanceKm(c.pos, frankfurt)

    # timed:
    #     var c = select(City).count
    #     echo "c.count=", c
    # timed:        
    #     c = select(City).where(iso3 == "DEU").count
    #     echo "iso3 in DEU, c.count=", c
    # timed:        
    #     c = select(City).where(iso3 == "DEU" and city in ["Frankfurt", "Berlin", "München"]).count
    #     echo "iso3 in DEU and city in [Frankfurt,Berlin,München], c.count=", c
    # timed:        
    #     c = select(City).where((iso3 == "ESP" or iso3 == "DEU") and city in ["Madrid", "Frankfurt", "Berlin", "München"]).count
    #     echo "(iso3 == ESP or DEU) and city in [Madrid, Frankfurt,Berlin,München], c.count=", c
    #     for c in select(City).where((iso3 == "ESP" or iso3 == "DEU") and city in ["Madrid", "Frankfurt", "Berlin", "München"]):
    #         echo c.iso3," ", c.city
    # timed:        
    #     c = select(City).where(iso3 in ["DEU"]).count
    #     echo "iso3 in [DEU], c.count=", c
    # timed:        
    #     c = select(City).where("DEU" in iso3).count
    #     echo "DEU in iso3, c.count=", c
    # timed:        
    #     c = select(City).where(iso3 in ["DEU", "ESP"]).count
    #     echo "iso3 in [DEU,ESP] c.count=", c
    # timed:
    #     c = select(City).where(iso3 notin ["DEU"]).count
    #     echo "iso3 notin [DEU] c=", c
    # timed:
    #     c = select(City).where(iso3 notin ["DEU", "ESP"]).count
    #     echo "iso3 notin [DEU, ESP] c=", c

    #var c  = select(City).where(iso3 in ["DEU", "ESP"]):
    #echo c.len

    #let c in select(City).where(iso3 notin ["DEU", "ESP"]).groupBy(iso3, city, population).count:
    #echo c

    #for c in select(City).where(iso3 in ["DEU", "ESP"] and "HotSpot" in pois):
    #    echo c     

    #for c in select(City).where(iso3 == "DEU").where(population between 100000 and 200000):
    #    echo c