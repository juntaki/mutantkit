# MutantKit plugin

Mutation testing for Swift and Apple-platform projects. This plugin adds one
skill that lets a coding agent check project readiness, plan and run mutation
testing, inspect surviving mutants, and gate CI on test-suite strength.

The plugin contains no hooks or MCP servers. The skill drives the `mutantkit`
command-line tool, which you install separately:

```bash
brew install juntaki/mutantkit/mutantkit
```

To install the plugin in Claude Code:

```
/plugin marketplace add juntaki/mutantkit
/plugin install mutantkit@mutantkit
```

Source, documentation and issues: <https://github.com/juntaki/mutantkit>.
Licensed under Apache-2.0.
