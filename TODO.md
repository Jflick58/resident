# To do (yours)

- [ ] **GitHub connector:** create an OAuth app at github.com/settings/developers
      with the callback `com.jflick.resident://oauth`, then give Claude its client
      ID. Tick Enable Device Flow; no secret is needed. Until then GitHub can be added by
      hand in Settings > Connectors > Add Connector > Advanced.
- [ ] **Gmail and Google Calendar connectors:** in Google Cloud Console open
      the personal-mode quick setup for Workspace MCP servers (or create a
      project and switch on the Gmail and Calendar APIs and their MCP
      services), then create an OAuth client of type **iOS** with bundle ID
      `com.jflick.resident` and tick **Use this client for an AI-powered
      agent**. Put its ID in `Config/Local.xcconfig` as `GOOGLE_CLIENT_ID`,
      or paste it under Advanced in Settings > Connectors > Add Connector,
      then tap Gmail or Google Calendar. The services have to be on in the
      project the client ID was made in: the digits before its dash are that
      project's number.
