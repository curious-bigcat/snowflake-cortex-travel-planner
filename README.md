# Travel Planner AI — Snowflake Cortex + AWS Bedrock AgentCore

An enterprise-grade, multi-agent travel planning system for Asia-Pacific and Japan destinations. It generates complete, data-driven travel itineraries — flights, hotels, traveler reviews, and day-wise plans — from a single natural language prompt.

## Architecture

```
User (Streamlit UI)
  |  prompt: "Plan a 5-day trip from Delhi to Tokyo..."
  v
Streamlit App (streamlit_coordinator_travel_agent.py)
  |  boto3.client("bedrock-agentcore").invoke_agent_runtime(...)
  v
AWS Bedrock AgentCore Runtime
  |  Runs travel_agent.py -> invoke(payload)
  v
Strands Agent Coordinator (travel_agent.py)
  |
  +-- Tool 1: Snowflake Cortex Agent (REST API)
  |     |-- Cortex Analyst (flight + hotel semantic views)
  |     |-- Cortex Search (travel guide documents)
  |     +-- Data-to-chart
  |
  +-- Tool 2: Bedrock Knowledge Base (traveler reviews)
  |     +-- TripAdvisor-style reviews from S3
  |
  +-- Tool 3: Wikipedia (destination enrichment)
        +-- City overviews and images
```

### Data Sources

| Source | What It Contains | Technology |
|--------|-----------------|------------|
| Snowflake | Flight routes, hotel listings, travel guides | Cortex Agent + Analyst + Search |
| Bedrock KB | Traveler reviews (TripAdvisor-style) | S3 + OpenSearch Serverless |
| Wikipedia | Destination overviews and images | REST API |

### Key Technologies

| Layer | Technology |
|-------|------------|
| LLM | Anthropic Claude via AWS Bedrock |
| Agent Framework | AWS Strands Agents |
| Agent Runtime | AWS Bedrock AgentCore |
| Structured Data | Snowflake (Cortex Agent, Analyst, Search, MCP Server) |
| Review Data | AWS Bedrock Knowledge Base (S3 + OpenSearch Serverless) |
| Frontend | Streamlit |
| IaC | AWS CloudFormation |

## Project Structure

```
snowflake_cortex_agents_aws_agentcore/
├── travel_agent.py                         # Strands agent (Snowflake + KB + Wikipedia)
├── streamlit_coordinator_travel_agent.py   # Streamlit frontend UI
├── snowflake_setup_worksheet.sql           # Snowflake setup (tables, semantic views, search, MCP)
├── FLIGHT_DATA.csv                         # ~2000 flight routes (APAC + Japan + India)
├── HOTEL_DATA.csv                          # ~230 hotels across 30+ cities
├── APAC_Japan_Travel_Guide.md              # Travel guide for Cortex Search
├── travel_reviews/
│   └── apac_travel_reviews.md              # TripAdvisor-style reviews for Bedrock KB
├── knowledge_base_cfn.yaml                 # CloudFormation: Bedrock KB + S3 + OpenSearch
├── agentcore-prereqs.yaml                  # CloudFormation: IAM, ECR, Secrets Manager
├── bedrock_agentcore.yaml                  # AgentCore agent config
├── requirements.txt                        # Python dependencies
├── Dockerfile                              # Container build
└── README.md
```

## Setup Guide

### Step 1: Snowflake Setup

1. Open `snowflake_setup_worksheet.sql` in Snowsight
2. Execute phases 1-6 to create database, tables, load data, and set up Cortex Search
3. Execute phase 7 to create semantic views (FLIGHT_SEMANTIC_VIEW, HOTEL_SEMANTIC_VIEW)
4. Create the Cortex Agent via Snowsight UI (phase 8 instructions)
5. Execute phase 9 to create the MCP Server
6. Execute phases 10-11 for security roles and PAT setup

**Upload data files to Snowflake stages:**
```sql
PUT file://FLIGHT_DATA.csv @data AUTO_COMPRESS=FALSE;
PUT file://HOTEL_DATA.csv @data AUTO_COMPRESS=FALSE;
PUT file://APAC_Japan_Travel_Guide.md @docs AUTO_COMPRESS=FALSE;
```

### Step 2: AWS Bedrock Knowledge Base

1. Deploy the infrastructure:
```bash
aws cloudformation deploy \
  --template-file knowledge_base_cfn.yaml \
  --stack-name travel-planner-kb \
  --capabilities CAPABILITY_NAMED_IAM
```

2. Upload traveler reviews to S3:
```bash
BUCKET=$(aws cloudformation describe-stacks --stack-name travel-planner-kb \
  --query 'Stacks[0].Outputs[?OutputKey==`TravelReviewsBucketName`].OutputValue' --output text)
aws s3 cp travel_reviews/apac_travel_reviews.md s3://$BUCKET/reviews/
```

3. Create the Knowledge Base via AWS Console or CLI (see output comments in the CloudFormation template)

4. Sync the data source to ingest reviews

### Step 3: AWS AgentCore Prerequisites

Deploy IAM role, ECR repo, and secrets:
```bash
aws cloudformation deploy \
  --template-file agentcore-prereqs.yaml \
  --stack-name travel-planner-agentcore \
  --capabilities CAPABILITY_NAMED_IAM \
  --parameter-overrides \
    SnowflakeAccount=<your-account> \
    SnowflakeAuthToken=<your-pat> \
    KnowledgeBaseId=<your-kb-id>
```

### Step 4: Run the Agent Locally

```bash
pip install -r requirements.txt
export AGENTCORE_SECRET_NAME="<secret-arn>"
# Or set env vars directly:
export SNOWFLAKE_ACCOUNT="<account>"
export SNOWFLAKE_AUTH_TOKEN="<token>"
export KNOWLEDGE_BASE_ID="<kb-id>"
python travel_agent.py
```

Test:
```bash
curl -X POST http://localhost:8080/invocations \
  -H "Content-Type: application/json" \
  -d '{"prompt": "Plan a 5-day trip from Delhi to Tokyo with hotels and sightseeing"}'
```

### Step 5: Deploy to AgentCore

```bash
pip install bedrock-agentcore-starter-toolkit
agentcore configure -e travel_agent.py
agentcore launch
agentcore invoke '{"prompt": "Find cheapest flights from Mumbai to Singapore"}'
```

### Step 6: Streamlit UI

```bash
streamlit run streamlit_coordinator_travel_agent.py
```

Configure in the sidebar:
1. AWS Region (e.g., `us-east-1`)
2. Agent ARN (from AgentCore deploy)
3. Enter a travel prompt and click "Plan My Trip"

## MCP Server (for Claude Desktop / Cortex Code)

The Snowflake MCP Server exposes flight search, hotel search, and travel guide search as tools for any MCP-compatible client.

**Claude Desktop config** (`~/Library/Application Support/Claude/claude_desktop_config.json`):
```json
{
  "mcpServers": {
    "snowflake-travel": {
      "url": "https://<account>.snowflakecomputing.com/api/v2/databases/TRAVEL_DB/schemas/PUBLIC/mcp-servers/TRAVEL_MCP_SERVER"
    }
  }
}
```

## Data Coverage

**Flights:** ~2000 routes across 24+ cities with 4-6 airlines per route
- Hubs: Singapore, Delhi, Mumbai, Bengaluru, Tokyo, Osaka
- Destinations: All major APAC cities (Japan, Korea, China, SEA, India, ANZ)

**Hotels:** ~230 properties across 30+ cities
- Range: Budget (3-star) to Ultra-luxury
- Currencies: Local (JPY, KRW, INR, etc.)

**Travel Reviews:** 60+ TripAdvisor-style reviews across 26 cities
- Mix: Family, solo, couple, business, group travelers
- Content: Hotel mentions, food tips, transport, budget breakdowns

## Security

- All credentials stored in AWS Secrets Manager
- Snowflake access via Programmatic Access Tokens (not passwords)
- IAM least-privilege roles for AgentCore and Knowledge Base
- S3 bucket encryption (AES-256) and public access blocked
- Non-root Docker container user
