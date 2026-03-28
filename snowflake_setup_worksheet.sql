-- ============================================================
-- Snowflake Setup Worksheet for Travel Planner AI
-- Covers: Tables, Cortex Search, Semantic Views, Cortex Agent, MCP Server
-- ============================================================

-- ============================================================
-- PHASE 1: Database and Schema Setup
-- ============================================================
USE ROLE ACCOUNTADMIN;
CREATE OR REPLACE DATABASE TRAVEL_DB;
USE DATABASE TRAVEL_DB;
USE SCHEMA PUBLIC;

-- Enable cross-region Cortex if needed
ALTER ACCOUNT SET CORTEX_ENABLED_CROSS_REGION = 'ANY_REGION';

-- ============================================================
-- PHASE 2: Create Stages for Data and Documents
-- ============================================================
CREATE OR REPLACE STAGE docs ENCRYPTION = (TYPE = 'SNOWFLAKE_SSE') DIRECTORY = (ENABLE = TRUE);
CREATE OR REPLACE STAGE data ENCRYPTION = (TYPE = 'SNOWFLAKE_SSE');

-- Upload files to stages (run via Snowsight UI or SnowSQL):
-- PUT file://FLIGHT_DATA.csv @data AUTO_COMPRESS=FALSE;
-- PUT file://HOTEL_DATA.csv @data AUTO_COMPRESS=FALSE;
-- PUT file://APAC_Japan_Travel_Guide.md @docs AUTO_COMPRESS=FALSE;

-- ============================================================
-- PHASE 3: Create Tables
-- ============================================================
CREATE OR REPLACE TABLE FLIGHT_DATA (
    AIRLINE STRING,
    SOURCE STRING,
    DESTINATION STRING,
    NEAREST_AIRPORT_SOURCE STRING,
    NEAREST_AIRPORT_DESTINATION STRING,
    IATA_SOURCE STRING,
    IATA_DESTINATION STRING,
    ROUTE STRING,
    DEP_TIME TIME,
    ARRIVAL_TIME TIME,
    DURATION STRING,
    TOTAL_STOPS INT,
    ADDITIONAL_INFO STRING,
    PRICE INT,
    DIRECT_CONNECTING STRING
);

CREATE OR REPLACE TABLE HOTEL_DATA (
    HOTEL_NAME VARCHAR,
    HOTEL_RATING FLOAT,
    CITY VARCHAR,
    HOTEL_TYPE VARCHAR,
    BREAKFAST_INCLUDED VARCHAR,
    WIFI_INCLUDED VARCHAR,
    PARKING_INCLUDED VARCHAR,
    FACILITY_1 VARCHAR,
    FACILITY_2 VARCHAR,
    FACILITY_3 VARCHAR,
    FACILITY_4 VARCHAR,
    FACILITY_5 VARCHAR,
    HOTEL_PRICE NUMBER
);

-- ============================================================
-- PHASE 4: Load Data from CSVs
-- ============================================================
COPY INTO FLIGHT_DATA
FROM @data/FLIGHT_DATA.csv
FILE_FORMAT = (TYPE = 'CSV' FIELD_OPTIONALLY_ENCLOSED_BY='"' SKIP_HEADER=1);

COPY INTO HOTEL_DATA
FROM @data/HOTEL_DATA.csv
FILE_FORMAT = (TYPE = 'CSV' FIELD_OPTIONALLY_ENCLOSED_BY='"' SKIP_HEADER=1);

-- Verify data loaded
SELECT 'FLIGHT_DATA' AS TABLE_NAME, COUNT(*) AS ROW_COUNT FROM FLIGHT_DATA
UNION ALL
SELECT 'HOTEL_DATA', COUNT(*) FROM HOTEL_DATA;

-- ============================================================
-- PHASE 5: Parse Travel Guide Document and Create Chunks
-- ============================================================
-- Parse the markdown travel guide using Cortex PARSE_DOCUMENT
CREATE OR REPLACE TABLE RAW_TEXT_TRAVEL AS
SELECT
    RELATIVE_PATH,
    SIZE,
    FILE_URL,
    BUILD_SCOPED_FILE_URL(@TRAVEL_DB.PUBLIC.docs, RELATIVE_PATH) AS SCOPED_FILE_URL,
    TO_VARCHAR(
        SNOWFLAKE.CORTEX.PARSE_DOCUMENT(
            '@TRAVEL_DB.PUBLIC.docs',
            RELATIVE_PATH,
            {'mode': 'LAYOUT'}
        ):content
    ) AS EXTRACTED_LAYOUT
FROM
    DIRECTORY(@TRAVEL_DB.PUBLIC.docs);

-- Chunk the extracted text for semantic search
CREATE OR REPLACE TABLE DOCS_CHUNKS_TABLE (
    RELATIVE_PATH VARCHAR,
    SIZE NUMBER,
    FILE_URL VARCHAR,
    SCOPED_FILE_URL VARCHAR,
    CHUNK VARCHAR,
    CHUNK_INDEX INTEGER,
    CATEGORY VARCHAR
);

INSERT INTO DOCS_CHUNKS_TABLE (
    RELATIVE_PATH, SIZE, FILE_URL, SCOPED_FILE_URL, CHUNK, CHUNK_INDEX
)
SELECT
    RELATIVE_PATH,
    SIZE,
    FILE_URL,
    SCOPED_FILE_URL,
    c.VALUE::STRING AS CHUNK,
    c.INDEX::INTEGER AS CHUNK_INDEX
FROM
    RAW_TEXT_TRAVEL,
    LATERAL FLATTEN(
        INPUT => SNOWFLAKE.CORTEX.SPLIT_TEXT_RECURSIVE_CHARACTER(
            EXTRACTED_LAYOUT,
            'markdown',
            1512,
            256,
            ['\n\n', '\n', ' ', '']
        )
    ) c;

-- Classify and categorize chunks
CREATE OR REPLACE TEMPORARY TABLE DOCS_CATEGORIES AS
WITH unique_documents AS (
    SELECT DISTINCT RELATIVE_PATH, CHUNK
    FROM DOCS_CHUNKS_TABLE
    WHERE CHUNK_INDEX = 0
),
docs_category_cte AS (
    SELECT
        RELATIVE_PATH,
        TRIM(
            SNOWFLAKE.CORTEX.CLASSIFY_TEXT(
                'Title: ' || RELATIVE_PATH || ' Content: ' || CHUNK,
                ['Travel Guide', 'Itinerary', 'City Guide', 'Food Guide', 'Unknown']
            )['label'], '"'
        ) AS CATEGORY
    FROM unique_documents
)
SELECT * FROM docs_category_cte;

UPDATE DOCS_CHUNKS_TABLE
SET CATEGORY = dc.CATEGORY
FROM DOCS_CATEGORIES dc
WHERE DOCS_CHUNKS_TABLE.RELATIVE_PATH = dc.RELATIVE_PATH;

-- ============================================================
-- PHASE 6: Create Cortex Search Service
-- ============================================================
CREATE OR REPLACE CORTEX SEARCH SERVICE TRAVEL_SEARCH_SERVICE
ON chunk
ATTRIBUTES category
WAREHOUSE = COMPUTE_WH
TARGET_LAG = '1 minute'
AS (
    SELECT
        chunk,
        chunk_index,
        relative_path,
        file_url,
        category
    FROM DOCS_CHUNKS_TABLE
);

-- ============================================================
-- PHASE 7: Create Semantic Views for Cortex Analyst
-- ============================================================

-- Flight Semantic View
CREATE OR REPLACE SEMANTIC VIEW TRAVEL_DB.PUBLIC.FLIGHT_SEMANTIC_VIEW
  TABLES (
    flight_data AS TRAVEL_DB.PUBLIC.FLIGHT_DATA
      PRIMARY KEY (AIRLINE, ROUTE, DEP_TIME)
      WITH SYNONYMS = ('flights', 'air travel', 'flight options')
      COMMENT = 'Flight data covering major Asia-Pacific and Japan routes'
  )
  DIMENSIONS (
    flight_data.airline_name AS AIRLINE
      WITH SYNONYMS = ('carrier', 'airways', 'airline company')
      COMMENT = 'Name of the airline operating the flight',
    flight_data.origin_city AS SOURCE
      WITH SYNONYMS = ('from', 'origin', 'departure city', 'source city', 'flying from')
      COMMENT = 'City of departure',
    flight_data.destination_city AS DESTINATION
      WITH SYNONYMS = ('to', 'arrival city', 'going to', 'flying to', 'destination city')
      COMMENT = 'City of arrival',
    flight_data.origin_airport AS NEAREST_AIRPORT_SOURCE
      COMMENT = 'Full name of departure airport',
    flight_data.destination_airport AS NEAREST_AIRPORT_DESTINATION
      COMMENT = 'Full name of arrival airport',
    flight_data.origin_iata AS IATA_SOURCE
      WITH SYNONYMS = ('departure code', 'from airport code')
      COMMENT = 'IATA code of departure airport',
    flight_data.destination_iata AS IATA_DESTINATION
      WITH SYNONYMS = ('arrival code', 'to airport code')
      COMMENT = 'IATA code of arrival airport',
    flight_data.flight_route AS ROUTE
      WITH SYNONYMS = ('route', 'flight path')
      COMMENT = 'Flight route in format SRC -> DST',
    flight_data.departure_time AS DEP_TIME
      WITH SYNONYMS = ('takeoff time', 'departure', 'leaves at')
      COMMENT = 'Scheduled departure time',
    flight_data.arrival_time AS ARRIVAL_TIME
      WITH SYNONYMS = ('landing time', 'arrives at')
      COMMENT = 'Scheduled arrival time',
    flight_data.flight_duration AS DURATION
      WITH SYNONYMS = ('travel time', 'flight time', 'how long')
      COMMENT = 'Total flight duration',
    flight_data.additional_info AS ADDITIONAL_INFO
      WITH SYNONYMS = ('class', 'service info', 'meal info')
      COMMENT = 'Additional flight information such as class or meal service',
    flight_data.connection_type AS DIRECT_CONNECTING
      WITH SYNONYMS = ('direct flight', 'connecting flight', 'nonstop', 'layover')
      COMMENT = 'Whether the flight is direct or has connections'
  )
  FACTS (
    flight_data.ticket_price AS PRICE
      WITH SYNONYMS = ('cost', 'fare', 'ticket price', 'how much')
      COMMENT = 'Ticket price',
    flight_data.num_stops AS TOTAL_STOPS
      WITH SYNONYMS = ('stops', 'layovers', 'connections')
      COMMENT = 'Number of stops (0 = direct)'
  )
  METRICS (
    flight_data.avg_price AS AVG(PRICE)
      WITH SYNONYMS = ('average fare', 'average cost')
      COMMENT = 'Average ticket price across flights',
    flight_data.min_price AS MIN(PRICE)
      WITH SYNONYMS = ('cheapest', 'lowest fare', 'budget price')
      COMMENT = 'Minimum (cheapest) ticket price',
    flight_data.max_price AS MAX(PRICE)
      WITH SYNONYMS = ('most expensive', 'highest fare')
      COMMENT = 'Maximum (most expensive) ticket price',
    flight_data.flight_count AS COUNT(*)
      WITH SYNONYMS = ('number of flights', 'how many flights', 'total flights')
      COMMENT = 'Total number of flights'
  )
  COMMENT = 'Semantic view for flight data analysis across Asia-Pacific and Japan routes';

-- Hotel Semantic View
CREATE OR REPLACE SEMANTIC VIEW TRAVEL_DB.PUBLIC.HOTEL_SEMANTIC_VIEW
  TABLES (
    hotel_data AS TRAVEL_DB.PUBLIC.HOTEL_DATA
      PRIMARY KEY (HOTEL_NAME, CITY)
      WITH SYNONYMS = ('hotels', 'accommodations', 'places to stay', 'lodging')
      COMMENT = 'Hotel data for major Asia-Pacific cities'
  )
  DIMENSIONS (
    hotel_data.hotel_name AS HOTEL_NAME
      WITH SYNONYMS = ('hotel', 'property name', 'accommodation name')
      COMMENT = 'Name of the hotel',
    hotel_data.city AS CITY
      WITH SYNONYMS = ('location', 'city name', 'where', 'destination')
      COMMENT = 'City where the hotel is located',
    hotel_data.hotel_type AS HOTEL_TYPE
      WITH SYNONYMS = ('type', 'category', 'star rating category', 'property type')
      COMMENT = 'Type or category of hotel',
    hotel_data.breakfast AS BREAKFAST_INCLUDED
      WITH SYNONYMS = ('breakfast', 'morning meal', 'includes breakfast')
      COMMENT = 'Breakfast inclusion details',
    hotel_data.wifi AS WIFI_INCLUDED
      WITH SYNONYMS = ('internet', 'wifi', 'connectivity')
      COMMENT = 'Wi-Fi availability',
    hotel_data.parking AS PARKING_INCLUDED
      WITH SYNONYMS = ('parking', 'car park', 'vehicle parking')
      COMMENT = 'Parking availability and type',
    hotel_data.facility_1 AS FACILITY_1
      COMMENT = 'Primary facility or amenity',
    hotel_data.facility_2 AS FACILITY_2
      COMMENT = 'Secondary facility or amenity',
    hotel_data.facility_3 AS FACILITY_3
      COMMENT = 'Third facility or amenity',
    hotel_data.facility_4 AS FACILITY_4
      COMMENT = 'Fourth facility or amenity',
    hotel_data.facility_5 AS FACILITY_5
      COMMENT = 'Fifth facility or amenity'
  )
  FACTS (
    hotel_data.room_price AS HOTEL_PRICE
      WITH SYNONYMS = ('price', 'cost', 'rate', 'nightly rate', 'room rate', 'how much')
      COMMENT = 'Hotel room price per night',
    hotel_data.rating AS HOTEL_RATING
      WITH SYNONYMS = ('rating', 'stars', 'review score', 'quality rating')
      COMMENT = 'Hotel rating (0-5 scale)'
  )
  METRICS (
    hotel_data.avg_price AS AVG(HOTEL_PRICE)
      WITH SYNONYMS = ('average hotel price', 'average rate')
      COMMENT = 'Average hotel price per night',
    hotel_data.min_price AS MIN(HOTEL_PRICE)
      WITH SYNONYMS = ('cheapest hotel', 'lowest rate', 'budget hotel price')
      COMMENT = 'Minimum hotel price',
    hotel_data.max_price AS MAX(HOTEL_PRICE)
      WITH SYNONYMS = ('most expensive hotel', 'highest rate')
      COMMENT = 'Maximum hotel price',
    hotel_data.hotel_count AS COUNT(*)
      WITH SYNONYMS = ('number of hotels', 'how many hotels', 'total hotels')
      COMMENT = 'Total number of hotels',
    hotel_data.avg_rating AS AVG(HOTEL_RATING)
      WITH SYNONYMS = ('average rating', 'average review')
      COMMENT = 'Average hotel rating'
  )
  COMMENT = 'Semantic view for hotel data analysis across Asia-Pacific cities';

-- ============================================================
-- PHASE 8: Create Cortex Agent
-- ============================================================
-- The Cortex Agent orchestrates Analyst + Search tools internally
-- Create this via Snowsight UI: AI & ML > Cortex Agents > Create Agent
-- Configure with:
--   Name: TRAVEL_AGENT
--   Tools:
--     1. Cortex Analyst tool using FLIGHT_SEMANTIC_VIEW
--     2. Cortex Analyst tool using HOTEL_SEMANTIC_VIEW
--     3. Cortex Search tool using TRAVEL_SEARCH_SERVICE
--     4. Data-to-chart tool
--   Instructions: "You are a travel planning assistant. Help users find flights,
--     hotels, and create travel itineraries for Asia-Pacific destinations.
--     When users ask about flights, use the flight analyst tool.
--     When users ask about hotels, use the hotel analyst tool.
--     When users ask about travel guides or itineraries, use the search tool.
--     Always provide helpful, structured recommendations."

-- Alternatively, if CREATE AGENT DDL is available in your account:
-- CREATE OR REPLACE CORTEX AGENT TRAVEL_DB.PUBLIC.TRAVEL_AGENT
--   MODEL = 'claude-3-5-sonnet'
--   TOOLS = (
--     CORTEX_ANALYST(SEMANTIC_VIEW => 'TRAVEL_DB.PUBLIC.FLIGHT_SEMANTIC_VIEW'),
--     CORTEX_ANALYST(SEMANTIC_VIEW => 'TRAVEL_DB.PUBLIC.HOTEL_SEMANTIC_VIEW'),
--     CORTEX_SEARCH(SERVICE => 'TRAVEL_DB.PUBLIC.TRAVEL_SEARCH_SERVICE'),
--     DATA_TO_CHART()
--   )
--   INSTRUCTIONS = 'You are a travel planning assistant for Asia-Pacific destinations...';

-- Verify agent exists after creation
SHOW AGENTS IN SCHEMA TRAVEL_DB.PUBLIC;

-- ============================================================
-- PHASE 9: Create MCP Server
-- ============================================================
-- The MCP Server exposes Cortex tools via JSON-RPC 2.0 protocol
-- for external AI clients (Claude Desktop, Cortex Code, etc.)

CREATE OR REPLACE MCP SERVER TRAVEL_DB.PUBLIC.TRAVEL_MCP_SERVER
  FROM SPECIFICATION $$
    tools:
      - name: "flight-search"
        type: "CORTEX_ANALYST_MESSAGE"
        identifier: "TRAVEL_DB.PUBLIC.FLIGHT_SEMANTIC_VIEW"
        description: "Search and analyze flight data across Asia-Pacific and Japan routes. Find flights by origin, destination, airline, price, duration, and stops."
        title: "Flight Search"
      - name: "hotel-search"
        type: "CORTEX_ANALYST_MESSAGE"
        identifier: "TRAVEL_DB.PUBLIC.HOTEL_SEMANTIC_VIEW"
        description: "Search and analyze hotel data across Asia-Pacific cities. Find hotels by city, rating, price, type, and facilities."
        title: "Hotel Search"
      - name: "travel-guide-search"
        type: "CORTEX_SEARCH_SERVICE_QUERY"
        identifier: "TRAVEL_DB.PUBLIC.TRAVEL_SEARCH_SERVICE"
        description: "Search travel guides for city information, itinerary suggestions, cultural tips, food recommendations, and practical travel advice for APAC destinations."
        title: "Travel Guide Search"
  $$;

-- Verify MCP server
SHOW MCP SERVERS IN SCHEMA TRAVEL_DB.PUBLIC;
DESCRIBE MCP SERVER TRAVEL_DB.PUBLIC.TRAVEL_MCP_SERVER;

-- ============================================================
-- PHASE 10: Security and Access Setup
-- ============================================================

-- Create a role for MCP consumers
CREATE ROLE IF NOT EXISTS TRAVEL_MCP_CONSUMER_ROLE;

-- Grant basic access
GRANT USAGE ON DATABASE TRAVEL_DB TO ROLE TRAVEL_MCP_CONSUMER_ROLE;
GRANT USAGE ON SCHEMA TRAVEL_DB.PUBLIC TO ROLE TRAVEL_MCP_CONSUMER_ROLE;
GRANT USAGE ON WAREHOUSE COMPUTE_WH TO ROLE TRAVEL_MCP_CONSUMER_ROLE;

-- Grant MCP server access
GRANT USAGE ON MCP SERVER TRAVEL_DB.PUBLIC.TRAVEL_MCP_SERVER TO ROLE TRAVEL_MCP_CONSUMER_ROLE;

-- Grant access to each underlying tool
GRANT USAGE ON CORTEX SEARCH SERVICE TRAVEL_DB.PUBLIC.TRAVEL_SEARCH_SERVICE TO ROLE TRAVEL_MCP_CONSUMER_ROLE;
GRANT SELECT ON ALL TABLES IN SCHEMA TRAVEL_DB.PUBLIC TO ROLE TRAVEL_MCP_CONSUMER_ROLE;
GRANT REFERENCES, SELECT ON SEMANTIC VIEW TRAVEL_DB.PUBLIC.FLIGHT_SEMANTIC_VIEW TO ROLE TRAVEL_MCP_CONSUMER_ROLE;
GRANT REFERENCES, SELECT ON SEMANTIC VIEW TRAVEL_DB.PUBLIC.HOTEL_SEMANTIC_VIEW TO ROLE TRAVEL_MCP_CONSUMER_ROLE;

-- Grant to your user (replace YOUR_USER)
-- GRANT ROLE TRAVEL_MCP_CONSUMER_ROLE TO USER YOUR_USER;

-- ============================================================
-- PHASE 11: Create Authentication Policy for MCP (PAT)
-- ============================================================
-- Create authentication policy for Programmatic Access Tokens
CREATE OR REPLACE AUTHENTICATION POLICY TRAVEL_DB.PUBLIC.TRAVEL_PAT_AUTH_POLICY
  AUTHENTICATION_METHODS = (PASSWORD, PROGRAMMATIC_ACCESS_TOKEN)
  CLIENT_TYPES = (SNOWFLAKE_UI, DRIVERS, SNOWSQL);

-- Apply to your user (replace YOUR_USER):
-- ALTER USER YOUR_USER SET AUTHENTICATION POLICY = TRAVEL_DB.PUBLIC.TRAVEL_PAT_AUTH_POLICY;

-- Create a programmatic access token (replace YOUR_USER):
-- ALTER USER YOUR_USER ADD PROGRAMMATIC ACCESS TOKEN travel_mcp_token;

-- ============================================================
-- PHASE 12: MCP Server Connection Config (for external clients)
-- ============================================================
-- Claude Desktop config (~/Library/Application Support/Claude/claude_desktop_config.json):
-- {
--   "mcpServers": {
--     "snowflake-travel": {
--       "url": "https://<your-account>.snowflakecomputing.com/api/v2/databases/TRAVEL_DB/schemas/PUBLIC/mcp-servers/TRAVEL_MCP_SERVER"
--     }
--   }
-- }

-- Cortex Code / Snowflake MCP Server config:
-- Use snowflake-labs-mcp package with tools_config.yaml pointing to:
--   agent_services:
--     - service_name: TRAVEL_AGENT
--       database_name: TRAVEL_DB
--       schema_name: PUBLIC
--   search_services:
--     - service_name: TRAVEL_SEARCH_SERVICE
--       database_name: TRAVEL_DB
--       schema_name: PUBLIC
--   analyst_services:
--     - service_name: flight_analyst
--       semantic_model: TRAVEL_DB.PUBLIC.FLIGHT_SEMANTIC_VIEW
--     - service_name: hotel_analyst
--       semantic_model: TRAVEL_DB.PUBLIC.HOTEL_SEMANTIC_VIEW

-- ============================================================
-- PHASE 13: Verification Queries
-- ============================================================

-- Check table data
SELECT COUNT(*) AS flight_count FROM FLIGHT_DATA;
SELECT COUNT(*) AS hotel_count FROM HOTEL_DATA;
SELECT COUNT(*) AS chunk_count FROM DOCS_CHUNKS_TABLE;

-- Sample flights
SELECT DISTINCT SOURCE, DESTINATION FROM FLIGHT_DATA ORDER BY SOURCE LIMIT 50;

-- Sample hotels by city
SELECT CITY, COUNT(*) AS hotel_count, AVG(HOTEL_RATING) AS avg_rating
FROM HOTEL_DATA
GROUP BY CITY
ORDER BY hotel_count DESC;

-- Test Cortex Search
-- SELECT SNOWFLAKE.CORTEX.SEARCH_PREVIEW('TRAVEL_SEARCH_SERVICE', 'best time to visit Tokyo', 3);

-- Test Cortex Agent (if created)
-- SELECT SNOWFLAKE.CORTEX.DATA_AGENT_RUN(
--   'TRAVEL_DB.PUBLIC.TRAVEL_AGENT',
--   'Find cheapest direct flights from Delhi to Tokyo'
-- );
