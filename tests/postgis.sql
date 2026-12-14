\set ON_ERROR_STOP on

-- Transforms need the PROJ database; geography distance needs GEOS and the spheroid code.
DO $test$
DECLARE
	x float8;
	metres float8;
BEGIN
	x := ST_X(ST_Transform(ST_SetSRID(ST_MakePoint(-0.1278, 51.5074), 4326), 3857));
	IF abs(x - (-14226.63)) > 1 THEN
		RAISE EXCEPTION 'unexpected transformed x: %', x;
	END IF;
	-- London to Paris is about 343.5 km
	metres := ST_Distance('SRID=4326;POINT(-0.1278 51.5074)'::geography, 'SRID=4326;POINT(2.3522 48.8566)'::geography);
	IF metres NOT BETWEEN 343000 AND 344500 THEN
		RAISE EXCEPTION 'unexpected geography distance: %', metres;
	END IF;
	IF NOT ST_Intersects(ST_Buffer('POINT(0 0)'::geometry, 1), 'POINT(0.5 0.5)'::geometry) THEN
		RAISE EXCEPTION 'buffer/intersects failed';
	END IF;
END
$test$;

-- Typical lookup: which sites fall inside a risk area, using a spatial index.
CREATE TEMP TABLE sites (id int PRIMARY KEY, geom geometry(Point, 4326));
-- 100 x 100 grid, 0.1 degrees apart, covering longitude -5 to 4.9 and latitude 37 to 46.9
INSERT INTO sites SELECT g, ST_SetSRID(ST_MakePoint(-5 + (g % 100) * 0.1, 37 + (g / 100) * 0.1), 4326) FROM generate_series(0, 9999) g;
CREATE INDEX sites_geom ON sites USING gist (geom);
ANALYZE sites;
SET enable_seqscan = off;

DO $test$
DECLARE
	-- longitude 0 to 2 and latitude 40 to 42: 21 x 21 grid points
	risk geometry := ST_MakeEnvelope(-0.05, 39.95, 2.05, 42.05, 4326);
	plan json;
	hits int;
BEGIN
	EXECUTE format('EXPLAIN (FORMAT JSON, COSTS OFF) SELECT id FROM sites WHERE ST_Intersects(geom, %L::geometry)', risk) INTO plan;
	IF plan::text NOT LIKE '%sites_geom%' THEN
		RAISE EXCEPTION 'spatial index not used: %', plan;
	END IF;
	SELECT count(*) INTO hits FROM sites WHERE ST_Intersects(geom, risk);
	IF hits <> 441 THEN
		RAISE EXCEPTION 'expected 441 sites in the risk area, got %', hits;
	END IF;
	-- sites within 50 km of a point, measured on the spheroid
	SELECT count(*) INTO hits FROM sites WHERE ST_DWithin(geom::geography, 'SRID=4326;POINT(1 41)'::geography, 50000);
	IF hits = 0 THEN
		RAISE EXCEPTION 'no sites found within 50 km';
	END IF;
END
$test$;
