"""
Travel Planner AI Agent — Strands + Bedrock AgentCore

Architecture:
  Coordinator Agent (Strands Agent Graph)
  ├── Snowflake Cortex Agent tool — flights, hotels, travel guides (structured data)
  ├── Bedrock Knowledge Base tool — traveler reviews from TripAdvisor/travel sites
  └── Wikipedia tool — destination overview enrichment

Data Flow:
  User prompt → Coordinator → [parallel: Snowflake + KB + Wikipedia] → Combined response
"""

import os
import json
import requests
import datetime
import decimal
import urllib.parse
import logging

from strands import Agent, tool
from strands.models import BedrockModel
from strands_tools import retrieve
from bedrock_agentcore.runtime import BedrockAgentCoreApp

logging.basicConfig(level=logging.INFO)
logger = logging.getLogger(__name__)

# ============================================================
# Configuration — loaded from AWS Secrets Manager or env vars
# ============================================================

def load_secrets_from_aws(secret_name, region_name=None):
    """Load secrets from AWS Secrets Manager into environment variables."""
    try:
        import boto3
        session = boto3.session.Session()
        if region_name is None:
            region_name = os.environ.get('AWS_REGION', 'us-east-1')
        client = session.client(service_name='secretsmanager', region_name=region_name)
        secret = client.get_secret_value(SecretId=secret_name)['SecretString']
        for k, v in json.loads(secret).items():
            os.environ[k] = v
        return json.loads(secret)
    except Exception as e:
        logger.warning(f"Could not load secrets from AWS Secrets Manager: {e}")
        return {}


def try_load_secrets():
    sn = os.environ.get(
        'AGENTCORE_SECRET_NAME',
        'arn:aws:secretsmanager:us-east-1:484577546576:secret:agentcore/travelplanner/credentials-tmqDBh'
    )
    if sn:
        load_secrets_from_aws(sn)


try_load_secrets()

# Snowflake config
_raw_acct = os.getenv("SNOWFLAKE_ACCOUNT", "")
if _raw_acct:
    _acct = _raw_acct.strip().replace("https://", "").replace("http://", "").split("/")[0]
    if ".snowflakecomputing.com" in _acct:
        _acct = _acct.split(".snowflakecomputing.com")[0]
    SNOWFLAKE_ACCOUNT = _acct
else:
    SNOWFLAKE_ACCOUNT = ""

SNOWFLAKE_DATABASE = os.getenv("SNOWFLAKE_DATABASE", "TRAVEL_DB")
SNOWFLAKE_SCHEMA = os.getenv("SNOWFLAKE_SCHEMA", "PUBLIC")
CORTEX_AGENT_NAME = os.getenv("CORTEX_AGENT_NAME", "TRAVEL_AGENT")
CORTEX_BASE_URL = os.getenv("CORTEX_BASE_URL", f"https://{SNOWFLAKE_ACCOUNT}.snowflakecomputing.com")

# Bedrock KB config
KNOWLEDGE_BASE_ID = os.getenv("KNOWLEDGE_BASE_ID", "")
KB_REGION = os.getenv("AWS_REGION", "us-east-1")

# LLM model
MODEL_ID = os.getenv("MODEL_ID", "us.anthropic.claude-sonnet-4-20250514-v1:0")

# Wikipedia
WIKI_BASE_URL = os.getenv("WIKI_BASE_URL", "https://en.wikipedia.org/api/rest_v1")
WIKI_USER_AGENT = os.getenv("WIKI_USER_AGENT", "TravelPlannerAgent/2.0 (Snowflake-AWS-AgentCore)")


# ============================================================
# Utility helpers
# ============================================================

def make_json_safe(obj):
    """Recursively convert non-serializable types to safe equivalents."""
    if isinstance(obj, dict):
        return {k: make_json_safe(v) for k, v in obj.items()}
    if isinstance(obj, list):
        return [make_json_safe(v) for v in obj]
    if isinstance(obj, (datetime.datetime, datetime.date, datetime.time)):
        return str(obj)
    if isinstance(obj, decimal.Decimal):
        return float(obj)
    return obj


def _canon_ident(ident: str) -> str:
    """Normalize Snowflake identifiers for REST paths."""
    if not isinstance(ident, str):
        return ident
    if '"' in ident:
        return ident
    if ident.islower():
        return ident.upper()
    return ident


# ============================================================
# Tool 1: Snowflake Cortex Agent (flights, hotels, travel guides)
# ============================================================

def _parse_cortex_sse(raw: str):
    """Parse a Cortex Agent text/event-stream response."""
    last = None
    event_type = None
    data_lines = []
    for ln in raw.splitlines():
        stripped = ln.strip()
        if stripped == "":
            if event_type == "response" and data_lines:
                try:
                    last = json.loads("\n".join(data_lines))
                except Exception:
                    pass
            event_type = None
            data_lines = []
            continue
        if ln.startswith("event:"):
            event_type = ln.split(":", 1)[1].strip()
        elif ln.startswith("data:"):
            data_lines.append(ln.split(":", 1)[1].lstrip())
    if event_type == "response" and data_lines:
        try:
            last = json.loads("\n".join(data_lines))
        except Exception:
            pass
    return last if last is not None else {"raw": raw}


def _extract_agent_text(agent_resp):
    """Extract main text answer from a Cortex Agent response."""
    if isinstance(agent_resp, str):
        return agent_resp
    if not isinstance(agent_resp, dict):
        return str(agent_resp)
    for key in ("output", "answer", "text"):
        val = agent_resp.get(key)
        if isinstance(val, str):
            return val
    content = agent_resp.get("content")
    if isinstance(content, list):
        texts = []
        for item in content:
            if isinstance(item, dict) and item.get("type") == "text" and isinstance(item.get("text"), str):
                texts.append(item["text"])
        if texts:
            return "\n\n".join(texts)
    msg = agent_resp.get("message") or agent_resp.get("final_message")
    if isinstance(msg, dict):
        contents = msg.get("content") or []
        if isinstance(contents, list):
            for c in contents:
                if isinstance(c, dict) and c.get("type") == "text" and isinstance(c.get("text"), str):
                    return c["text"]
    return json.dumps(make_json_safe(agent_resp))


@tool
def search_snowflake(query: str) -> str:
    """Search Snowflake Cortex Agent for flight data, hotel data, and travel guide information.

    Use this tool when the user asks about:
    - Flights (routes, airlines, prices, durations, direct vs connecting)
    - Hotels (cities, ratings, prices, facilities, types)
    - Travel itineraries and city guides from the structured travel database

    Args:
        query: Natural language question about flights, hotels, or travel plans.
    """
    token = os.getenv("SNOWFLAKE_AUTH_TOKEN")
    if not token:
        return "Error: SNOWFLAKE_AUTH_TOKEN is not set."

    db = _canon_ident(SNOWFLAKE_DATABASE)
    sch = _canon_ident(SNOWFLAKE_SCHEMA)
    name = _canon_ident(CORTEX_AGENT_NAME)
    url = f"{CORTEX_BASE_URL}/api/v2/databases/{db}/schemas/{sch}/agents/{name}:run"
    headers = {
        "Authorization": f"Bearer {token}",
        "Content-Type": "application/json",
        "Accept": "text/event-stream",
        "X-Snowflake-Authorization-Token-Type": "PROGRAMMATIC_ACCESS_TOKEN",
    }
    body = {
        "messages": [
            {"role": "user", "content": [{"type": "text", "text": str(query)}]}
        ]
    }
    timeout_s = int(os.getenv("CORTEX_AGENT_TIMEOUT_SECONDS", "90"))
    try:
        resp = requests.post(url, headers=headers, json=body, timeout=timeout_s)
        resp.raise_for_status()
        ctype = resp.headers.get("Content-Type", "")
        raw_text = resp.text or ""
        if "text/event-stream" in ctype and raw_text:
            parsed = _parse_cortex_sse(raw_text)
        elif "application/json" in ctype:
            try:
                parsed = resp.json()
            except Exception:
                parsed = {"raw": raw_text}
        else:
            parsed = {"raw": raw_text}
        return _extract_agent_text(parsed)
    except Exception as e:
        return f"Snowflake Cortex Agent error: {e}"


# ============================================================
# Tool 2: Wikipedia Destination Enrichment
# ============================================================

@tool
def wiki_destination_lookup(destination: str) -> str:
    """Look up Wikipedia summary for a travel destination city or country.

    Use this tool to enrich travel plans with destination overviews, images,
    and key facts about cities the user is traveling to.

    Args:
        destination: Name of the city or country (e.g., 'Tokyo', 'Bali', 'Singapore').
    """
    title = (destination or "").strip()
    if not title:
        return "Error: empty destination name"

    encoded_title = urllib.parse.quote(title.replace(" ", "_"))
    url = f"{WIKI_BASE_URL}/page/summary/{encoded_title}"
    headers = {"User-Agent": WIKI_USER_AGENT}
    timeout_s = int(os.getenv("WIKI_TIMEOUT_SECONDS", "10"))

    try:
        resp = requests.get(url, headers=headers, timeout=timeout_s)
        if resp.status_code == 404:
            return f"No Wikipedia article found for '{title}'."
        resp.raise_for_status()
        data = resp.json()
        extract = data.get("extract", "")
        description = data.get("description", "")
        content_urls = data.get("content_urls", {})
        page_url = content_urls.get("desktop", {}).get("page", "")
        thumb = (data.get("thumbnail") or {}).get("source", "")

        result = f"## {data.get('title', title)}\n"
        if description:
            result += f"*{description}*\n\n"
        if extract:
            result += f"{extract}\n\n"
        if thumb:
            result += f"![Thumbnail]({thumb})\n\n"
        if page_url:
            result += f"[Read more on Wikipedia]({page_url})\n"
        return result
    except Exception as e:
        return f"Wikipedia lookup error for '{title}': {e}"


# ============================================================
# Coordinator Agent — orchestrates all tools
# ============================================================

model = BedrockModel(model_id=MODEL_ID)

SYSTEM_PROMPT = """You are an expert travel planning assistant specializing in Asia-Pacific and Japan destinations.

You have access to three powerful tools:

1. **search_snowflake** — Query the Snowflake database for:
   - Flight data (routes, airlines, prices, durations between APAC cities)
   - Hotel data (properties, ratings, prices, facilities across APAC cities)
   - Structured travel guides and itineraries

2. **retrieve** — Search the traveler reviews knowledge base containing real TripAdvisor-style
   reviews from travelers who visited APAC destinations. Use this for:
   - What real travelers say about specific destinations
   - Hotel reviews and recommendations from actual guests
   - Practical tips and warnings from experienced travelers
   - Seasonal advice and budget breakdowns from review data

3. **wiki_destination_lookup** — Get Wikipedia overviews for destination cities.
   Use this to provide background context about destinations.

When a user asks you to plan a trip:
1. Use search_snowflake to find relevant flights and hotels
2. Use retrieve to find traveler reviews and practical tips for the destinations
3. Use wiki_destination_lookup for destination background (optional, for enrichment)
4. Combine all information into a comprehensive, well-structured travel plan

Always structure your response with:
- **Flight Options**: Best flight recommendations with prices
- **Hotel Recommendations**: Top hotel picks with ratings and prices
- **Day-by-Day Itinerary**: Suggested activities for each day
- **Traveler Tips**: Insights from real traveler reviews
- **Budget Estimate**: Approximate cost breakdown

Be specific, practical, and helpful. Mention real hotel names, actual prices, and genuine traveler insights."""

# Build the agent with all three tools
coordinator = Agent(
    model=model,
    tools=[search_snowflake, retrieve, wiki_destination_lookup],
    system_prompt=SYSTEM_PROMPT,
)

# ============================================================
# Bedrock AgentCore Runtime
# ============================================================

app = BedrockAgentCoreApp()


@app.entrypoint
def invoke(payload):
    """Main entrypoint for AgentCore runtime invocations.

    Expected payload:
      {"prompt": "Plan a 5-day trip from Delhi to Tokyo..."}
    """
    user_input = payload.get("prompt") or payload.get("query") or ""
    if not user_input:
        return {"error": "No prompt provided. Send {'prompt': 'your travel question'}"}

    logger.info(f"Processing travel query: {user_input[:100]}...")

    try:
        result = coordinator(user_input)

        # Extract the text response
        response_text = ""
        if hasattr(result, 'message') and isinstance(result.message, dict):
            content = result.message.get('content', [])
            if isinstance(content, list):
                for item in content:
                    if isinstance(item, dict) and item.get('type') == 'text':
                        response_text += item.get('text', '')
            elif isinstance(content, str):
                response_text = content
        elif hasattr(result, 'message') and isinstance(result.message, str):
            response_text = result.message
        else:
            response_text = str(result)

        return {
            "best_trip_recommendation": response_text,
            "raw_context": make_json_safe({
                "sources": ["snowflake_cortex_agent", "bedrock_knowledge_base", "wikipedia"],
                "model": MODEL_ID,
                "snowflake_account": SNOWFLAKE_ACCOUNT,
                "knowledge_base_id": KNOWLEDGE_BASE_ID,
            })
        }
    except Exception as e:
        logger.error(f"Agent execution error: {e}", exc_info=True)
        return {
            "error": str(e),
            "raw_context": {"model": MODEL_ID}
        }


if __name__ == "__main__":
    app.run()
