import PluginKit

// GitHub issues as a source of tickets.
PluginServer(id: "github-issues", handlers: GitHubIssues.handlers).run()
