import PluginKit

// Jira Cloud as a source of tickets.
PluginServer(id: "jira", handlers: JiraTickets.handlers).run()
