# frozen_string_literal: true

module Newsman
  module CLI
    # The help of each command: what "newsman help <command>" prints.
    #
    # The same texts as the PHP, Node.js, Python and Go tools, except where they name the language.
    HELP = {
      "api" => <<~TEXT.chomp,
        Usage: newsman api <namespace.method> [--name=value ...] [options]

        Calls any operation of the NewsMAN API and prints the answer as JSON.

        Parameters
          --name=value          One parameter, by its API name: --list_id=1000
          --name:json=JSON      The value as JSON, exactly: --firstname:json=null, --props:json='{"city":"Cluj"}'
          --name:file=PATH      The content of a file as the value: --html:file=newsletter.html
          -p name=value         The same as --name=value, for a name that clashes with an option
          --data=JSON           All the parameters as one JSON object; --data=@file.json, or --data=- for the standard input
        A required parameter that may be null is sent as null when it is left out.

        Options
          --all                 Follow the pages of a paged operation and print every item
          --page-size=N         Items asked per call, with --all
          --max-items=N         Stop after N items, with --all
          --jsonl               Print a list one item per line
          --compact             Print JSON on one line
          --csv                 Ask for CSV, for the operations that offer it
          --dry-run             Show the request and send nothing
          --yes                 Do not ask before an operation that sends messages or deletes
          --force               Call an operation this version does not know

        Examples
          newsman api list.all
          newsman api subscriber.getByEmail --list_id=1000 --email=john@example.org
          newsman api subscriber.search --list_id=1000 --keywords=example.org --status=subscribed --all --jsonl
      TEXT
      "describe" => <<~TEXT.chomp,
        Usage: newsman describe <namespace.method> [--json]

        Shows what an operation does: its parameters, its answer, its errors and its rate limit.
      TEXT
      "list-methods" => <<~TEXT.chomp,
        Usage: newsman list-methods [namespace] [--read | --write] [--search=TEXT] [--names] [--json]

        Lists the operations of the API. The third column says what an operation does:
        read, write, send (makes NewsMAN send messages) or delete (removes or unsubscribes).

          --read          Only the operations that read
          --write         Only the operations that change something
          --search=TEXT   Only the operations whose name or summary has the text
          --names         Only the names, one per line
      TEXT
      "lists" => <<~TEXT.chomp,
        Usage: newsman lists [--json]

        Shows the lists of the account: id, type (newsletter or sms) and name.
      TEXT
      "subscriber" => <<~TEXT.chomp,
        Usage: newsman subscriber <list_id> <email> [--json]

        Looks up a subscriber of a list by email address.
      TEXT
      "send-status" => <<~TEXT.chomp,
        Usage: newsman send-status <list_id> <send_id> <email> [--account-id=ID] [--json]

        Says what became of a transactional email for one recipient: pending (nothing known yet),
        sent, viewed, clicked, bounced or rejected, with the history entries it was read from.
        The send id is the one NewsMAN answered the send with. NewsMAN writes the history a
        moment after the send, so a status asked at once is usually "pending".

          --account-id=ID      The SMTP account the message was sent from. Pass it when NewsMAN
                               answers "Could not find the SMTP account".

        The exit code is 0 whatever the state is; read the state from the output (--json for scripts).
      TEXT
      "subscribe" => <<~TEXT.chomp,
        Usage: newsman subscribe <list_id> <email> [options]

        Subscribes an address to a list. An address that unsubscribed before is subscribed again.

          --firstname=NAME     First name
          --lastname=NAME      Last name
          --ip=ADDRESS         The IP address the person subscribed from. Default 0.0.0.0, for "not known":
                               NewsMAN refuses an empty value and 127.0.0.1
          --prop name=value    A property of the subscriber; may be repeated
          --double-opt-in      Send a confirmation email first; the person is subscribed after the click.
                               This sends an email, so it asks first (or needs --yes)
          --form-id=ID         With --double-opt-in: the NewsMAN form whose confirmation email is used
      TEXT
      "unsubscribe" => <<~TEXT.chomp,
        Usage: newsman unsubscribe <list_id> <email> [--ip=ADDRESS] [--yes]

        Unsubscribes an address from a list. Asks first, or needs --yes.
      TEXT
      "import" => <<~TEXT.chomp,
        Usage: newsman import <list_id> <file> [options]

        Imports subscribers from a file. NewsMAN does the import in the background.

        The file is CSV with a header line (.csv; comma, semicolon or tab), JSON Lines (.jsonl,
        .ndjson: one JSON object per line) or JSON (.json: a list of objects). The column
        "email" is required; "firstname", "lastname" and "ip" are the usual others; any other
        column is saved as a property of the subscriber.

          --segment=ID         Add the subscribers to a segment; may be repeated
          --delay=SECONDS      Start the import later
          --wait               Wait until NewsMAN finishes and print the result
          --wait-timeout=SEC   The longest time to wait (default 600)
      TEXT
      "login" => <<~TEXT.chomp,
        Usage: newsman login [--profile=NAME] [--token=TOKEN] [--endpoint=URL] [--read-only] [--make-default]

        Checks a token against NewsMAN and saves it as a profile on this computer, in a file
        only you can read. The token is your user id, a dash and an API key: 12345-abcdef...
        Without --token the token is asked for, or read from the standard input.

          --profile=NAME    The name of the profile (default: "default")
          --read-only       Commands that use this profile never change anything
          --make-default    Use this profile when no profile is named
      TEXT
      "logout" => <<~TEXT.chomp,
        Usage: newsman logout [--profile=NAME]

        Removes a saved profile from this computer. The API key itself stays valid: delete it
        in the NewsMAN account (Account > API) to revoke it.
      TEXT
      "profiles" => <<~TEXT.chomp,
        Usage: newsman profiles [--json]

        Lists the saved profiles. The API keys are never shown.
      TEXT
      "doctor" => <<~TEXT.chomp,
        Usage: newsman doctor [--json]

        Checks the Ruby setup, where the token comes from, and that NewsMAN accepts it.
      TEXT
      "mcp" => <<~TEXT.chomp
        Usage: newsman mcp [--allow-writes] [--allow=PATTERN ...]

        Runs as a Model Context Protocol server on the standard input and output, so an AI
        agent can explore and call the NewsMAN API.

        The server is read-only unless --allow-writes is given. Even then, an operation that
        sends messages or deletes runs only when the agent passes "confirm": true, and each
        tool has a dry run.

          --allow-writes     Let the agent run operations that change data
          --allow=PATTERN    Only offer the operations that match; may be repeated.
                             A pattern is an operation or a namespace with a star: subscriber.*, list.all
      TEXT
    }.freeze
  end
end
