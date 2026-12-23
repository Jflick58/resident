# How the harness works

The detail behind the [README](../README.md): what each part of the harness
does, with the file to read for it. The app was called Harness while it was
being built, and the two packages keep that name (`HarnessKit`, `HarnessMLX`).


- **Agent loop** (`Agent.swift`): generate, run requested tools, feed results
  back, up to 8 steps (14 with a connector's tools declared, 26 with the file
  tools). The model cannot see that limit, so it is told how many calls it has
  left when a third remain and again at three. On the last step it is told it
  has none and to say what is still to do;
  the tools stay declared so the start of the prompt does not change, and are
  taken away only if it calls one anyway. A turn that ends this way can be
  carried on (see Resumable turns). Identical repeated calls are refused,
  tool results are clipped, and a step where the model only thinks and runs out
  of tokens is retried once with thinking off.
- **Context budget**: old tool results are shortened first, then whole old
  turns are dropped. The system prompt and latest user turn always survive.
- **Prompt**: the preset's own instructions, the skills and connectors on
  offer (one line each), the date, then memory. It says nothing about any
  particular tool; each tool's own description says when to use it.
- **Two classes of tool**: the built-in tools (web search, page reader,
  JavaScript, memory, skills, visuals) have a switch each, are all on in a new
  preset, and are always declared when on. Everything else is a connector
  (Calendar and Reminders on the device, and any MCP server added), switched
  per preset and opened on demand as described below.
- **Tools**: web search (DuckDuckGo HTML endpoint, on-device, no key), page
  reader (HTML to text, then BM25 passage ranking against the question so a
  long page costs a few hundred tokens), JavaScript (JavaScriptCore, no network
  or files, 5 second limit), memory (one small text file the user can edit),
  visuals (`VisualTool.swift`: the model draws a chart, diagram or plan as SVG
  or HTML; the markup is cleaned, the page it is shown in carries a
  Content-Security-Policy that runs no script but its own size report and loads
  nothing from anywhere, and the view cancels every navigation past the load,
  so the drawing is seen, not described, and nothing about it leaves the phone)
- **On-device provider** (`MLXEngine.swift`): keeps one `ChatSession` and feeds
  it only messages it has not seen, so each agent step processes new tokens
  rather than the whole transcript. Thinking is switched through the model's
  chat template and capped with a token budget at the Low and Medium levels.
  A model whose weights fill the device's memory thinks only when it is
  switched on in the chat: on a 12 GB phone a 27B's replies with thinking fell
  from 6 tokens a second to 2 over 400 tokens, and without it came at 7.
  Tool calls are held to valid syntax by a grammar (`ToolCallGrammar.swift`)
  for models that write them as tagged JSON, which of the recommended ones is
  Qwen 3: text and thinking stay free, and once the model opens a tool call
  only a declared tool name and schema-valid arguments can follow. LFM3, Qwen
  3.5 and Bonsai write calls in other forms, which the grammar does not cover
  yet (`harness-spike <model> --probe` says which a model is).
- **Connectors** (`PersonalTools.swift`, `EventKitSource.swift`): Calendar and
  Reminders, switched on per preset like tools. They read and write the
  device's own calendar and reminders through EventKit, ask for access the
  first time a tool needs it, and take dates the way small models write them
  ("tomorrow 5pm", "friday", `2026-11-15 17:00`).
- **Files** (`HarnessKit/Code`): a third connector on the device, with the
  five tools a coding agent has and the names it gives them: `list_files`,
  `search_files`, `read_file`, `edit_file`, `write_file`. They work on one
  folder (`Workspace`) and know nothing of where a file came from. The folder
  is the app's Documents folder, which the Files app shows as Resident under
  On My iPhone: what the user puts there the tools can work on, and what a
  model writes the user can take out. Nothing but files goes in it, and a
  cloned repository there is left out of the device's backups.
  Small models tuned for code have seen that loop endlessly, so an edit
  is the text to find and the text that replaces it, never the whole file
  written back; a long file is read a part at a time; a search prints
  `path:line: text`; a path that is nearly right gets "did you mean".
  A search looks for the text as written, and reads it as a pattern only when
  that finds nothing (`.tint` is code, not "any letter, then tint"). It shows
  the files and folders named after the word before the lines that hold it,
  the project's own files before vendored ones, and lines too long to have
  been written by hand last; one that shows only what earlier searches showed
  says there is no more to find. An edit that would leave a JSON file no
  longer valid JSON is refused. With a cloned repository in the folder, the
  eighth look with nothing changed, and every sixth after it, begins with a
  line telling the model to choose: make the change in the best place it has
  read, or ask the user the one thing it still needs to know. Asked to change
  an app's accent colour in a repository of 960 files, LFM3 1.7B found the
  file that sets it on its fifth call and spent its other twenty looking for
  a better one.
- **GitHub at the two ends** (`RepositoryCopy.swift`, `RepositoryHost.swift`):
  with the GitHub connector signed in, Files gains two tools and no more.
  `repo_clone` downloads a repository into a folder of its own, named
  after it, beside whatever else is in the files folder, and
  `repo_open_pull_request` sends back the files changed there: the branch, the
  commit and the upload are the harness's business, and the model only says
  what the pull request is called. Everything between is the file tools. A
  file of the repository may be named with its folder (`rocket/web/styles.css`,
  as the tools print it) or from inside it (`web/styles.css`, as the user says
  it). One repository is kept at a time. While these two are there, GitHub's
  connector comes without its own tools for changing code (make a branch, write
  a file back whole, create a pull request): they cannot see what was changed
  on the device, and with both ways in front of it a model left for them after
  its edit in 6 pull request tasks of 23. A call to one of their names, or to
  one a model makes up (`github_open_pull_request`), is answered with the tool
  that does the job. Given GitHub's own tools alone, Bonsai 9B finished 7 of
  13 pull request tasks; this way LFM3 1.7B finishes 23 of 23.
- **MCP connectors with sign-in** (`HarnessKit/MCP`, `ConnectorsModel.swift`):
  Settings > Connectors adds any MCP server reachable over the web (Streamable
  HTTP), from a short list of suggestions or by address. If the server wants a
  sign-in, the app finds its authorization server (RFC 9728 and RFC 8414, with
  the older fixed paths as a fallback), registers itself (RFC 7591), and runs
  the authorization code flow with PKCE in the system sign-in browser, so the
  app never sees a password. Tokens live in the Keychain and are renewed
  without the user; when renewal fails the connector shows "Sign in needed"
  and the model is told to say so. GitHub does not let apps register
  themselves, so it signs in with a short code typed at github.com (the device
  flow, RFC 8628), which needs a client ID and no secret; the ID is built in
  from `Config/Local.xcconfig` or entered under Advanced. A new connector is switched on in the preset new chats use; each
  preset has a switch per connector and each connector a switch per tool.
  Tool names are prefixed with the connector's name, and results are cut at 6,000 characters so one answer cannot fill a
  small model's context. Tool definitions are trimmed before the model sees
  them (`SchemaTrim`): descriptions to 600 characters and parameter
  descriptions to 120, both at a sentence end where possible; validation
  details, defaults and the insides of nested objects are dropped; lists of
  allowed values stop at 12. Names, types and required parameters are kept. `swift run harness-mcp <url> [--register]` in
  `HarnessKit` checks a server from the command line, and
  `node tools/mock-mcp-server.mjs` is a local server with sign-in to try the
  flow without an account.
- **Two protocols, and questions from a server** (`MCPClient.swift`,
  `MCPQuestion.swift`, `ApprovalView.swift`): the first request to a server
  asks which protocol it speaks (`server/discover`). A server on 2026-07-28
  gets no handshake and no session: every request names the protocol, the app
  and what the app can do, in its body and again in headers
  (`MCP-Protocol-Version`, `Mcp-Method`, `Mcp-Name`, and `Mcp-Param-…` for
  the parameters a tool marks). Any other answer means an older server, which
  gets the handshake as before (2025-06-18). On the newer protocol a tool call
  can come back asking for the user's answer first, as Google's servers do
  before they send mail, invite people or delete. The app shows the server's
  message and its choices in a sheet, then makes the call again with the
  answer and the server's own note, unchanged. One question with fixed answers
  is a list of buttons; anything else is a form of text, number, switch and
  pick-list fields. The model never sees the question and cannot answer it: it
  gets the result, and after a refusal a line telling it not to try again
  another way. With the app off screen, as in a shortcut, nothing is asked and
  the model is told the user has to open the app. `-demoApproval choice|form`
  shows a sample of each, and the mock server's second address,
  `http://localhost:8765/ask`, is a server on the newer protocol that asks
  before it sends; `-answerApproval <n>` gives its nth answer for you.
- **Connectors opened on demand**: connector tools are never declared up
  front. The model sees one line
  per connector (its purpose and its first ten tool names) and a
  `use_connector` tool. Opening a connector declares its tools if it has 8 or
  fewer, otherwise the 6 that best match what the model said it needs and the
  user's message (keyword ranking, tool names weighted over descriptions); the
  rest are listed by name so it can ask again. Naming a connector in a message
  opens it without a model step, and the service's own usage notes go into the prompt. Opened tools stay declared for the rest of
  the chat, at most 12 at once and within a quarter of the context (4,000
  tokens at most), the least recently used dropping out first; one opening
  takes at most three quarters of that. A
  held-back tool called by name is run anyway, and if that call fails the
  error carries the tool's parameters. Opening a connector whose tools are
  already declared says so, and to call the tool by its own name. Only a
  skill's steps bring in the tools they name: a file or a page that names a
  tool is something to read, not a request for it.
- **Gmail and Google Calendar**: on the suggested list, against Google's
  hosted servers. Google does not let an app register itself, so the client ID
  comes from `Config/Local.xcconfig` or from Advanced: an iOS client for the
  app's bundle ID, made with "Use this client for an AI-powered agent" ticked,
  in a project with the Gmail and Calendar MCP services switched on. The
  permissions asked for are the fewest the switched-on tools need, so the
  tools for labels, filters and the trash stay off. Sign-in, listing,
  reading mail and an approval before sending have all run against a real
  Gmail account on a phone; Google Calendar has not been tried. Google Drive
  and Google Docs are on the list too and have not been signed in to: Drive
  finds a document, reads it as plain text and makes new ones, and may change
  only the files it made; Docs reads a document as its full structure and
  edits one by ID, with an edit format that is likely too much for a small
  model beyond replacing text. A 403 that carries the tool list means the
  MCP service is off in the project the client ID was made in, and the app
  says so. Calendars from a
  Google account added in iOS Settings still appear through the built-in
  Calendar connector with no setup.
- **Skills** (`Skill.swift`, `SkillsView.swift`): instructions for one kind of
  task. The prompt carries one line per skill (name and when to use it); the
  `use_skill` tool loads the steps only when a task matches. Four ship with
  the app (write-email, plan-day, summarize, open-pull-request); Settings > Skills edits them,
  adds new ones, and imports a `SKILL.md`. Loading one declares the connector
  tools its steps name and ends by listing them as ready to call. A connector's
  opening names the skills that are about it: the ones that use its tools, and
  the ones whose summary names the service, so a model that opens GitHub to
  open a pull request is pointed at the skill for it.
- **Photos and documents** (`Attachments.swift`, `DocumentReader.swift`): the
  + button attaches photos (library or camera) and files. PDFs are read page
  by page with PDFKit, scanned pages and photos through on-device text
  recognition; text, Markdown, CSV, JSON, code, HTML and RTF are read as text.
  The model gets the first 3,000 characters or so of each document and a
  `read_document` tool to read a page by number or search the rest, so a long
  file does not fill the context. A model that cannot see images gets the
  text found in the photo instead.
- **Memory controls** (`MemoryView`): a switch that turns memory off entirely,
  tap to edit a fact, swipe to remove, Forget Everything. The model can
  correct or remove a fact through `save_memory`'s `forget` argument. Each
  agent has its own Memory switch too: with it off, the agent is given none
  of the saved facts and saves none (`PromptBuilder` decides, so no request
  can miss it).
- **Dictation** (`Dictation.swift`): the mic button in the message field
  writes what you say into it. The app runs its own speech model, Parakeet
  (the 220 MB "redux" build, through the FluidAudio package), downloaded on
  first use. Only the microphone permission is asked for. While listening,
  everything heard so far is transcribed again about once a second.
  If Xcode hangs at "Resolve Package Graph" on a fresh checkout, it is stuck
  on a keychain lookup while fetching FluidAudio's binary; run
  `swift package --disable-keychain resolve` in any package that depends on
  FluidAudio once, which fills the shared cache Xcode reads.
- **Rejected tool calls** (`MLXEngine.recover`): the MLX library drops a call
  to a tool it was not told about, or one it cannot parse. The engine hands
  those to the agent as calls that fail with a readable error, so the model
  can correct itself instead of the turn ending empty.
- **Resumable turns** (`ChatModel.continueTurn`): the chat is saved after every
  finished step. A turn cut off by the app closing shows a Continue button;
  one paused by the app going to the background carries on by itself when the
  app returns. Finished tool calls are not repeated. A turn that used all its
  steps shows Continue too: the answer the model was made to give is dropped
  and the turn picks up after its last tool result, with its steps afresh.
- **Fit check** (`ModelFit.swift`): from a Hugging Face link, without
  downloading weights, decides format (MLX or not), architecture, memory
  (weights + cache for the context + overhead, against what the device grants
  the app) and storage. Verdicts: runs well, will run with a shorter context,
  too large, or unsupported, each with a one-sentence reason. A model too
  large for what the app may hold can still run where its weights fit in three
  quarters of the device's memory: they are used straight from their file,
  which the system does not count against the app, and the list says it fills
  the device's memory and will be slow, below the models that run well. That is decided for each model from
  its size, with no setting; everything smaller loads the ordinary way.
- **Builds** (`ModelCatalog.swift`): a recommended model may name a lighter
  build of the same weights. The list offers whichever leaves the conversation
  the most room on the device, and the better-rounded one when they leave the
  same: LFM3 1.7B is its 6-bit build where that fits with a full-length chat
  and its 4-bit build elsewhere. An installed build that is not the one
  offered goes by its repository's name, so no two models share one.
