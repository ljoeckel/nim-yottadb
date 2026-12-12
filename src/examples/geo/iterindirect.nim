import yottadb

# .key	full key, e.g. "^LL(HAUS,ELEKTRIK)"
# .keys	full key as seq[string]
# .kv	(key, value) tuple
# .val	value only
# .count	number of matching subscripts
# .reverse

proc variant1() =
    for country in OrderItr ^City.key:
        var cnt = 0
        for city in OrderItr @country(""):
            let lat = Get @country(city,"lat")
            inc cnt
        echo country, " ", cnt
        


proc variant2() =
    for country in OrderItr ^City:
        var cnt = 0
        for city in OrderItr ^City(country):
            let lat = Get ^City(country, city, "lat")
            inc cnt
        echo country, " ", cnt


variant2()