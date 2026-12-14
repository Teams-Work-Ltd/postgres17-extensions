\set ON_ERROR_STOP on

-- Every extension RDS offers alongside PostGIS must install and work in a fresh database.
CREATE EXTENSION postgis_raster;
SET postgis.gdal_enabled_drivers = 'ENABLE_ALL';
CREATE EXTENSION postgis_topology;
CREATE EXTENSION postgis_tiger_geocoder CASCADE;
CREATE EXTENSION address_standardizer;
CREATE EXTENSION address_standardizer_data_us;
CREATE EXTENSION pgrouting;

-- Four sites, two possible paths from 1 to 4: via 2 (cost 2) or via 3 (cost 4).
CREATE TEMP TABLE lanes (id bigint, source bigint, target bigint, cost float8, reverse_cost float8, blocked boolean DEFAULT false);
INSERT INTO lanes (id, source, target, cost, reverse_cost) VALUES (1, 1, 2, 1, 1), (2, 2, 4, 1, 1), (3, 1, 3, 2, 2), (4, 3, 4, 2, 2);

DO $test$
DECLARE
	cost float8;
	house text;
BEGIN
	IF NOT EXISTS (SELECT 1 FROM ST_GDALDrivers() WHERE short_name = 'GTiff') THEN
		RAISE EXCEPTION 'GDAL GTiff driver missing';
	END IF;
	IF ST_Value(ST_AddBand(ST_MakeEmptyRaster(2, 2, 0, 0, 1), 1, '8BUI', 7, 0), 1, 1) <> 7 THEN
		RAISE EXCEPTION 'raster value wrong';
	END IF;

	SELECT house_num INTO house FROM standardize_address('us_lex', 'us_gaz', 'us_rules', '1 Main St', 'Boston, MA 02101');
	IF house IS DISTINCT FROM '1' THEN
		RAISE EXCEPTION 'address standardizer returned house number %', house;
	END IF;

	SELECT max(agg_cost) INTO cost FROM pgr_dijkstra('SELECT id, source, target, cost, reverse_cost FROM lanes', 1, 4);
	IF cost <> 2 THEN
		RAISE EXCEPTION 'shortest path cost %, expected 2', cost;
	END IF;
	-- Block the lane from 2 to 4, as if it crossed a disruption area, and route around it.
	UPDATE lanes SET blocked = true WHERE id = 2;
	SELECT max(agg_cost) INTO cost FROM pgr_dijkstra('SELECT id, source, target, cost, reverse_cost FROM lanes WHERE NOT blocked', 1, 4);
	IF cost <> 4 THEN
		RAISE EXCEPTION 'detour cost %, expected 4', cost;
	END IF;
END
$test$;
