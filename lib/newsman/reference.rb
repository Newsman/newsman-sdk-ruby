# frozen_string_literal: true

require "json"

module Newsman
  # Everything known about an operation, as data: what it does, its parameters, its answer, its
  # error codes, examples, its rate limit, how it pages, and the notes on what the real API was
  # seen to do.
  #
  # It is what the command line tool prints and what the AI tools of Newsman::Agent read. It
  # makes no call to NewsMAN. The texts of the whole API (about half a megabyte) are read the
  # first time they are asked for.
  #
  #   op = Newsman::Reference.describe("subscriber.saveSubscribe")
  #   op["params"]["ip"]["description"]
  module Reference
    DOCS_FILE = File.expand_path("generated/docs.json", __dir__)
    private_constant :DOCS_FILE

    # The same note on several operations.
    NOTE_ACCOUNT_ID = "Without account_id NewsMAN looks for the SMTP account by the sender address of the list; " \
                      'when it finds none the answer is error 17003 "Could not find the SMTP account". Pass ' \
                      "account_id (the ID shown with the SMTP settings of the NewsMAN account) then."

    NOTE_QUEUED = 'The answer "queued" means only that the message was taken. A sender address on a domain ' \
                  'the SMTP account may not use is answered "queued" too, nothing is delivered, and the ' \
                  'history gets a "reject" entry with the reason "notallowed_from_domain <domain>". This ' \
                  "is by design: a message goes into a queue, and a " \
                  "reject, or a bounce after the delivery was tried for a while, comes later. Read " \
                  "transactional.emailHistory or accountHistory, or take the events from the transactional " \
                  "webhook, to see what happened."

    NOTE_TRANSACTIONAL_HISTORY = "count must be between 50 and 10000 (50 when left out); a smaller value is an " \
                                 "error. Entries come newest first as {action, timestamp, data: {email, send_id, " \
                                 "meta}}; actions seen: send, view, bounce, reject (a reject has the email but no " \
                                 "send_id). timestamp is in whole seconds, and before_timestamp leaves out the " \
                                 "entries of that second itself."

    NOTE_STATUS = "status takes one of subscribed, unsubscribed, bounced, inactivated. There is no value " \
                  'for "every status", and a status the API does not know is read as subscribed, without an ' \
                  'error. "spam" returns the unsubscribed rows: a known fault, so do not rely on it either way.'

    NOTE_ROWS = "A row has abonat_id (the subscriber id), email, firstname, lastname, subscription_status " \
                "and subscription_date, not the names the answer description gives. A subscriber with two " \
                "records on the list comes back as one row whose values are lists."

    NOTE_HISTORY_SETTING = "NewsMAN keeps this history only for a list that has it switched on: a setting of the " \
                           "list that NewsMAN sets on request (ask NewsMAN support). Without it the " \
                           "answer is an empty list, also after a newsletter was sent, while subscriber.history " \
                           'of a recipient has the "send" entry; the history starts when the setting is switched ' \
                           'on. Do not take an empty answer as "nothing happened".'

    NOTE_UNKNOWN_IP = 'ip: pass "0.0.0.0" when the address of the person is not known.'
    private_constant :NOTE_ACCOUNT_ID, :NOTE_QUEUED, :NOTE_TRANSACTIONAL_HISTORY, :NOTE_STATUS, :NOTE_ROWS,
                     :NOTE_HISTORY_SETTING, :NOTE_UNKNOWN_IP

    # Notes on single operations that NewsMAN's own reference does not carry: what the API was
    # seen to do when it was called. Kept by hand (the generator does not touch this file) and
    # kept the same as the notes of the other NewsMAN SDKs, where a note is added only for
    # behaviour that was checked against the real API. Operation id => notes.
    OPERATION_NOTES = {
      "subscriber.saveSubscribe" => [
        "ip: an empty value, 127.0.0.1 and text that is not an IP address are refused (code 122). " \
        'Pass "0.0.0.0" when the address of the person is not known.',
        "An address that is already on the list is updated: the names and props given replace the " \
        "stored ones, and an address that had unsubscribed is subscribed again.",
        "Addresses at example.com are refused (code 123)."
      ],
      "subscriber.saveUnsubscribe" => [NOTE_UNKNOWN_IP],
      "subscriber.saveUnsubscribeById" => [NOTE_UNKNOWN_IP],
      "subscriber.initSubscribe" => [
        NOTE_UNKNOWN_IP,
        "Sends a confirmation email; the person is subscribed only after the click.",
        "options.form_id must be the id of a form that exists: an unknown one makes the call " \
        "fail. Leave form_id out when there is none."
      ],
      "subscriber.search" => [
        NOTE_STATUS,
        "keywords may be an empty string (every address); since, start and limit may be null.",
        NOTE_ROWS
      ],
      "list.getSubscribers" => [
        "#{NOTE_STATUS} \"inactivated\" was seen to return nothing here while " \
        "subscriber.search returned the inactive addresses.",
        NOTE_ROWS
      ],
      "list.count" => [
        "The count is a little behind: it was seen to give a few less than subscriber.search " \
        "returns with the status subscribed."
      ],
      "list.getSubscriberTags" => [
        "In NewsMAN's reference, but the API answered \"Unknown method\" (code 404) when this SDK " \
        "version came out. Check that it answers before you rely on it."
      ],
      "transactional.messageSend" => [
        "message.attachments is a list of {name, content_type, content} and message.images a list " \
        "of {name, cid, content_type, content}, with content in base64; the HTML shows an image " \
        'as <img src="cid:THE_CID">. message.headers is a list of {name, value}, not a map. ' \
        "message.bcc is a list of addresses. message.cc is a list of addresses or of {email, " \
        "name} items (at most 50): every copy shows them in its Cc header and goes to them too, " \
        "so with two recipients a person in Cc gets two copies. message.replyto_email and " \
        "message.replyto_name set the Reply-To header. Other shapes are refused with " \
        "error 17005, and a field the API does not know is ignored without a word. NewsMAN points " \
        "to its older reference for more detail on the message: " \
        "https://kb.newsmansmtp.com/api/1.0/message.send (at most 25000 recipients in a call). " \
        "TransactionalMailer#send_email builds all of them from a plain email value.",
        NOTE_ACCOUNT_ID,
        NOTE_QUEUED
      ],
      "transactional.messageSendRaw" => [
        'Give recipients as a list of plain addresses: ["john@example.org"]. {email, name} items, ' \
        "which the description shows, are refused with an error that asks for a " \
        "list of email strings. TransactionalMailer#send_raw sends plain addresses.",
        NOTE_ACCOUNT_ID,
        NOTE_QUEUED
      ],
      "transactional.accountHistory" => [NOTE_ACCOUNT_ID, NOTE_TRANSACTIONAL_HISTORY],
      "transactional.emailHistory" => [NOTE_ACCOUNT_ID, NOTE_TRANSACTIONAL_HISTORY],
      "transactional.messageSendTemplate" => [
        "message needs template_id, html_template_id or text_template_id; an id the account does " \
        'not have is refused with error 17005 "No template found for <id>".',
        NOTE_ACCOUNT_ID,
        NOTE_QUEUED
      ],
      "transactional.templateSave" => [NOTE_ACCOUNT_ID, "Answers true."],
      "transactional.templateAll" => [
        NOTE_ACCOUNT_ID,
        'The answer is keyed by template id: {"my_id": {content, type, props}}; an empty list ' \
        "when there is none."
      ],
      "transactional.templateGet" => [NOTE_ACCOUNT_ID, "Answers {content, type, props}."],
      "transactional.templateRender" => [
        NOTE_ACCOUNT_ID,
        'Answers {content, engine, type, props}. Handlebars escapes HTML in the values ("7 & <b>" ' \
        'comes out as "7 &amp; &lt;b&gt;"). An unknown id is error 17006.'
      ],
      "transactional.templateDelete" => [NOTE_ACCOUNT_ID, "Answers true."],
      "newsletter.all" => [
        'status takes the numbers the description lists (5 is sent, 0 new, "1,5" for several) or ' \
        '"all". A word such as "sent" is not an error: it is read as status 0 (new, not ' \
        "confirmed), so the answer is usually an empty list. Keep to the numbers. A test send " \
        'from the editor ("[Test] ...") is not a newsletter and is not listed.',
        'In stats the key for unsubscribes is spelled "unsubcribes".'
      ],
      "subscriber.history" => [
        "Entries come newest first as {action, date, meta, timestamp} with the keys of meta " \
        'repeated beside it. A newsletter that was sent gives action "send" with newsletter_id ' \
        "and subject. date and timestamp are rounded to the minute."
      ],
      "newsletter.subscribersHistory" => [
        NOTE_HISTORY_SETTING,
        "With the setting on: entries come newest first as {subscriber_id, email, newsletter_id, " \
        'newsletter_subject, date, action, timestamp}, with the actions "send" and "view"; ' \
        'subscriber_id is a number in the "send" entry and text in the "view" entry. It pages ' \
        "like list.subscribersHistory (see the notes there): one entry less than count, nothing " \
        "for a whole number as before_timestamp, the cut a little before the cursor. " \
        "Client#paginate does all of this."
      ],
      "list.subscribersHistory" => [
        NOTE_HISTORY_SETTING,
        "With the setting on: entries come newest first as " \
        '{subscriber_id, email, date, action, timestamp}, with the actions "subscribe" and ' \
        '"unsubscribe" and a timestamp of four decimals. before_timestamp 0 starts from the ' \
        "newest. The answer holds one entry less than count asks for. As before_timestamp, a " \
        "whole number other than 0 gives nothing, and the decimals are read as a number of " \
        '1/10000 s ("5.777" is taken as 5.0777), so a cursor needs four decimals with the last ' \
        "one not 0; an entry is surely given only from 0.0002 after its timestamp. " \
        "Client#paginate does all of this: use it and do not page by hand.",
        'The actions of newsletters are in this history too: a "send" or "view" entry carries ' \
        "newsletter_id and newsletter_subject beside the other fields."
      ],
      "sms.campaignSubscribersHistory" => [
        NOTE_HISTORY_SETTING,
        "On an SMS list without the setting the answer is an empty list after a campaign was " \
        "sent (while campaignStats counts the send and subscriber.history of the recipient has " \
        'the "send" entry), and so is list.subscribersHistory of that list. Client#paginate ' \
        "walks it like list.subscribersHistory."
      ],
      "newsletter.confirm" => [
        "The newsletter is sent at once, to the segments set with newsletter.setSegments. Its " \
        "status goes to 1 (confirmed), then 2 (sending) and 5 (sent); for a small newsletter " \
        "this takes about a minute. stats.total_sent of newsletter.all can still be 0 at that " \
        "moment; newsletter.stats counts the sends a few minutes later."
      ],
      "sms.confirmCampaign" => [
        "The campaign is sent at once, to the segments set with sms.setCampaignSegments. " \
        "sms.campaignStatusActions gives status 1 (confirmed), then 2 (sending) and 5 (sent); " \
        "for a small campaign this takes about a minute. Each message takes credits, which " \
        "sms.getCurrentCreditsNumber shows a few minutes later."
      ],
      "segment.count" => [
        "For a segment made with segment.create and filled with segment.addSubscriber the count " \
        "can stay 0, while segment.getSubscribers lists the members and a newsletter sent to " \
        "the segment reaches them. To know who is " \
        "in such a segment, read segment.getSubscribers."
      ],
      "segment.refresh" => [
        "A segment made with segment.create has no conditions (its members are added with " \
        'segment.addSubscriber): for it the answer is error 144 "There are no conditions defined ' \
        'in the segment".'
      ],
      "segment.getSubscribers" => [
        "In a list of type sms the email field of a row holds the telephone number followed by " \
        '"@s".'
      ],
      "sms.sendone" => [
        'A number written with the country code and without "+" (40723123456) was delivered in a ' \
        "real send."
      ]
    }.transform_values(&:freeze).freeze

    @mutex = Mutex.new
    @docs = nil

    class << self
      # The texts, examples, errors and limits of every operation, as the API describes them:
      # operation id => {"id", "http", "ruby_name", "summary", "description", "params" => [...],
      # "returns", "errors", "rate_limit", "csv", "deprecated"}. Read once, then shared: the
      # whole structure is frozen.
      #
      # @return [Hash{String => Hash}]
      def docs
        @docs || @mutex.synchronize do
          @docs ||= JSON.parse(File.read(DOCS_FILE, encoding: "UTF-8"), freeze: true)
                        .to_h { |entry| [entry["id"], entry] }.freeze
        end
      end

      # The one-line summary of an operation; "" for an operation this version does not know.
      #
      # @param operation [String] "namespace.method"
      # @return [String]
      def summary(operation)
        docs[operation]&.fetch("summary", nil) || ""
      end

      # What the API was seen to do with an operation, where NewsMAN's reference does not say;
      # empty for an operation without notes. The list is the caller's own.
      #
      # @param operation [String] "namespace.method"
      # @return [Array<String>]
      def notes(operation)
        (OPERATION_NOTES[operation] || []).map(&:dup)
      end

      # @return [Array<String>] the ids of the operations that have notes, sorted
      def noted_operations = OPERATION_NOTES.keys.sort

      # Everything known about one operation; nil for an operation this version does not know.
      # The result is the caller's own: changing it changes nothing else.
      #
      #   Newsman::Reference.describe("subscriber.search")
      #   # {"id" => "subscriber.search", "http" => "GET", "ruby" => "subscriber.search",
      #   #  "effect" => "read", "summary" => ..., "description" => ..., "notes" => [...],
      #   #  "params" => {"list_id" => {"types" => "integer|string", "required" => true,
      #   #  "description" => ..., "example" => ...}, ...}, "returns" => {...}, "errors" => [...],
      #   #  "rate_limit" => {"bucket", "calls", "seconds"} or nil, "paging" => {...} or nil,
      #   #  "csv" => false, "deprecated" => false}
      #
      # A parameter has "example" only where the reference gives one (it may be nil: the
      # example null). "returns" is {"types" => "unknown", "description" => ""} where the
      # reference says nothing.
      #
      # @param operation [String] "namespace.method"
      # @return [Hash{String => Object}, nil]
      def describe(operation)
        info = Newsman.operation_info(operation) or return nil
        doc = docs[operation] || {}
        param_docs = (doc["params"] || []).to_h { |p| [p["name"], p] }

        params = info.params.to_h do |param|
          param_doc = param_docs[param.name] || {}
          entry = { "types" => param.types, "required" => param.required?,
                    "description" => (param_doc["description"] || "").dup }
          entry["example"] = thaw(param_doc["example"]) if param_doc.key?("example")
          [param.name, entry]
        end

        limit = info.rate_limit
        {
          "id" => operation,
          "http" => info.http_method,
          "ruby" => info.ruby_name,
          "effect" => info.risk.to_s,
          "summary" => (doc["summary"] || "").dup,
          "description" => (doc["description"] || "").dup,
          "notes" => notes(operation),
          "params" => params,
          "returns" => thaw(doc["returns"] || { "types" => "unknown", "description" => "" }),
          "errors" => thaw(doc["errors"] || []),
          "rate_limit" => limit && { "bucket" => limit.bucket, "calls" => limit.calls, "seconds" => limit.seconds },
          "paging" => paging(operation),
          "csv" => doc["csv"] == true,
          "deprecated" => doc["deprecated"] == true
        }
      end

      private

      def paging(operation)
        info = Newsman.paging_info(operation) or return nil
        info.to_h.to_h { |key, value| [key.to_s, value.is_a?(Symbol) ? value.to_s : value] }
      end

      # A copy that can be changed, of a part of the frozen texts.
      def thaw(value)
        case value
        when Hash then value.to_h { |key, item| [key, thaw(item)] }
        when Array then value.map { |item| thaw(item) }
        when String then value.dup
        else value
        end
      end
    end
  end
end
