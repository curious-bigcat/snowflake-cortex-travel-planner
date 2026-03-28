"""
Streamlit UI for the Travel Planner demo.

This file is intentionally kept thin: all heavy lifting (Cortex Agent calls,
Bedrock KB retrieval, Wikipedia lookups) is done in `travel_agent.py` via
Bedrock AgentCore. Here we:
- Collect a free-form travel prompt.
- Invoke the AgentCore runtime.
- Render the returned trip plan and metadata.
"""

import os, json, streamlit as st
import uuid, boto3
from botocore.config import Config

# ======================
# Basic Page & Style
# ======================
st.set_page_config("Travel Planner AI", "", layout="centered")

st.markdown(
    """
    <style>
      :root{--bg:#f7f8fb;--ink:#0f172a;--muted:#6b7280;--line:#e5e7eb;--brand:#1e3c72;--cta:#2563eb}
      html,body,[class*="css"]{background:var(--bg)!important;color:var(--ink)}
      .wrap{border:1px solid var(--line);border-radius:16px;padding:16px;background:#fff;box-shadow:0 8px 28px rgba(2,6,23,.06)}
      .title{display:flex;gap:10px;align-items:center;font:800 1.6rem system-ui;color:var(--brand)}
      .badge{display:inline-flex;gap:6px;align-items:center;font:700 .7rem system-ui;color:#1d4ed8;background:#eef2ff;border:1px solid #dbeafe;border-radius:999px;padding:2px 8px}
      .src-badge{display:inline-flex;gap:4px;align-items:center;font:600 .65rem system-ui;border-radius:999px;padding:2px 8px;margin:2px}
      .src-sf{color:#1565c0;background:#e3f2fd;border:1px solid #bbdefb}
      .src-kb{color:#e65100;background:#fff3e0;border:1px solid #ffcc80}
      .src-wiki{color:#2e7d32;background:#e8f5e9;border:1px solid #a5d6a7}
      .card{border:1px solid var(--line);border-radius:14px;padding:14px;background:#fff;box-shadow:0 6px 20px rgba(15,23,42,.06);margin:8px 0}
      .card h4{margin:0 0 6px;font:800 1.05rem system-ui;color:#1f5fbf}
      .muted{color:var(--muted)}
      .foot{margin-top:22px;color:#9aa3ad;font-size:.95rem;text-align:center;border-top:1px dashed var(--line);padding-top:10px}
    </style>
    """,
    unsafe_allow_html=True,
)

# ======================
# Sidebar (Region / ARN)
# ======================
st.sidebar.title("Settings")

def get_region():
    region = os.environ.get("AWS_REGION")
    if not region:
        region = st.sidebar.text_input("AWS Region", value="us-east-1", key="region_input")
    return region or "us-east-1"

REGION = get_region()

def get_agentcore_client(region_name=None):
    region = region_name or REGION
    read_t = int(os.environ.get("AGENTCORE_READ_TIMEOUT", "300"))
    conn_t = int(os.environ.get("AGENTCORE_CONNECT_TIMEOUT", "10"))
    cfg = Config(read_timeout=read_t, connect_timeout=conn_t)
    return boto3.client("bedrock-agentcore", region_name=region, config=cfg)

agent_arn = st.sidebar.text_input("Agent ARN", value="", key="agent_arn_input")

if "runtime_session_id" not in st.session_state:
    st.session_state.runtime_session_id = str(uuid.uuid4())
st.sidebar.caption("Session")
st.sidebar.code(st.session_state.runtime_session_id, language="bash")

# ======================
# Header
# ======================
st.markdown(
    """
    <div class="wrap">
      <div class="title">Travel Planner
        <span class="badge">AI Assistant</span>
      </div>
      <div class="kicker muted">One prompt &rarr; flights, hotels, reviews &amp; a day-wise plan.</div>
      <div style="margin-top:6px">
        <span class="src-badge src-sf">Snowflake Cortex</span>
        <span class="src-badge src-kb">Traveler Reviews KB</span>
        <span class="src-badge src-wiki">Wikipedia</span>
      </div>
    </div>
    """,
    unsafe_allow_html=True,
)

# ======================
# Trip prompt form
# ======================
with st.form("planner"):
    prompt = st.text_area(
        "Where do you want to go?",
        "Plan a 5-day trip from Delhi to Tokyo with hotels, flights, and sightseeing",
        height=110
    )
    submitted = st.form_submit_button("Plan My Trip")

# ======================
# Helpers (UI only)
# ======================
card = lambda t, h: st.markdown(f"<div class='card'><h4>{t}</h4>{h}</div>", unsafe_allow_html=True)

def parse_event_stream(lines_iter):
    """Minimal event-stream helper for AgentCore responses."""
    chunks = []
    for raw in lines_iter:
        if not raw:
            continue
        try:
            line = raw.decode("utf-8", errors="ignore")
        except Exception:
            line = str(raw)
        if line.startswith("data: "):
            chunks.append(line[6:])
    raw_text = "".join(chunks)
    try:
        return json.loads(raw_text), raw_text
    except Exception:
        return {"raw": raw_text}, raw_text

# ======================
# Submit flow: call Bedrock AgentCore runtime
# ======================
raw, data = None, None
if submitted:
    if not agent_arn:
        st.error("Agent ARN is required to invoke the agent. Please provide it in the sidebar.")
    else:
        try:
            with st.spinner("Planning your trip (querying Snowflake, reviews KB, and Wikipedia)..."):
                client = get_agentcore_client(REGION)
                payload = json.dumps({"prompt": prompt}).encode()
                response = client.invoke_agent_runtime(
                    agentRuntimeArn=agent_arn,
                    runtimeSessionId=st.session_state.runtime_session_id,
                    payload=payload
                )
                ct = response.get("contentType", "")
                if "text/event-stream" in ct:
                    data, raw = parse_event_stream(response["response"].iter_lines(chunk_size=10))
                elif "application/json" in ct:
                    raw = "".join([chunk.decode("utf-8") for chunk in response.get("response", [])])
                    try: data = json.loads(raw)
                    except Exception: data = {"raw": raw}
                else:
                    raw = str(response)
                    data = {"raw": raw}
        except Exception as e:
            st.error(f"Request failed: {e}")

# ======================
# Main Display: trip plan and metadata
# ======================
if data:
    best = data.get("best_trip_recommendation")
    raw_context = data.get("raw_context")
    error = data.get("error")

    if error:
        st.error(f"Agent error: {error}")

    if best:
        st.markdown("### Your Travel Plan")
        st.markdown(best)

    # Show data sources used
    if isinstance(raw_context, dict):
        sources = raw_context.get("sources")
        if isinstance(sources, list) and sources:
            source_labels = {
                "snowflake_cortex_agent": ("Snowflake Cortex Agent", "src-sf"),
                "bedrock_knowledge_base": ("Traveler Reviews KB", "src-kb"),
                "wikipedia": ("Wikipedia", "src-wiki"),
            }
            badges = ""
            for s in sources:
                label, cls = source_labels.get(s, (s, "src-sf"))
                badges += f'<span class="src-badge {cls}">{label}</span>'
            st.markdown(f"<div style='margin:8px 0'><strong>Sources used:</strong> {badges}</div>", unsafe_allow_html=True)

    # Debug expander
    if raw is not None:
        with st.expander("Debug: Backend Response", expanded=False):
            st.write("Session ID:", st.session_state.runtime_session_id)
            st.write("Agent ARN:", agent_arn)
            if raw_context:
                st.json(raw_context)
            else:
                st.write("Raw:", raw)

st.markdown(
    "<div class='foot'>&copy; 2025 Travel Planner AI &mdash; Powered by AWS Bedrock AgentCore, Strands Agents, Snowflake Cortex AI &amp; Bedrock Knowledge Bases</div>",
    unsafe_allow_html=True,
)
