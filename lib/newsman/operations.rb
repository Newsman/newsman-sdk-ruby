# frozen_string_literal: true

module Newsman
  # The rate limit a call counts against. Operations that share a limit have the same bucket
  # ("account" for the limit of all operations together).
  RateLimit = Data.define(:bucket, :calls, :seconds)

  # One parameter of an operation: its API name, the JSON types it accepts joined by "|"
  # ("integer|string"), and whether NewsMAN requires it (it may still accept null: see types).
  OperationParam = Data.define(:name, :types, :required) do
    alias_method :required?, :required
  end

  # One API operation: its id ("namespace.method"), the documented HTTP verb, the method on the
  # client ("subscriber.save_subscribe"), its parameters (required ones first), whether it can
  # answer with CSV text, the kind of effect it has, and the rate limit it counts against.
  Operation = Data.define(:id, :http_method, :ruby_name, :params, :csv, :risk, :rate_limit) do
    alias_method :csv?, :csv
  end

  # @api private
  OperationEntry = Data.define(:http, :ruby_name, :csv, :params, :required, :rate)

  # Operations whose name does not tell what they do.
  RISK_BY_HAND = {
    # Picking the winner sends it to the rest of the audience.
    "abtest.setWinner" => :send,
    # Switching a workflow on makes it send.
    "automation.setWorkflowStatus" => :send,
    # Replaces the webhook the list has.
    "webhook.setListWebhook" => :delete
  }.freeze
  private_constant :RISK_BY_HAND

  DELETE_START = /\A(delete|remove|clear|cancel|replace|mass|anonymi[sz]e)/
  DELETE_INSIDE = /(Delete|Remove|Unsubscribe|Anonymi[sz]e)/
  SEND_START = /\A(send|messageSend|confirm|schedule|resume|restart|initSubscribe)/
  private_constant :DELETE_START, :DELETE_INSIDE, :SEND_START

  class << self
    # @return [Array<String>] every operation id, sorted
    def operations = REGISTRY.keys.sort

    # @return [Array<String>] every API namespace, sorted
    def namespaces = operations.map { |id| id.split(".", 2).first }.uniq

    # @param id [String] an operation id, "namespace.method"
    # @return [Operation, nil] the operation, nil when the registry does not know it
    def operation_info(id)
      entry = REGISTRY[id] or return nil
      params = entry.params.each_with_index.map do |(name, types), i|
        OperationParam.new(name: name, types: types, required: i < entry.required)
      end
      Operation.new(id: id, http_method: entry.http, ruby_name: entry.ruby_name, params: params.freeze,
                    csv: entry.csv, risk: operation_risk(id), rate_limit: operation_rate_limit(id))
    end

    # @return [Boolean] true when the operation only reads data (it is documented as GET)
    def read?(id) = REGISTRY[id]&.http == "GET"

    # What kind of effect the operation has: :read, :write, :send (NewsMAN sends messages to
    # people), :delete (it removes data, unsubscribes or anonymises people, cancels a send) or
    # :unknown (not in the registry). It is worked out from the documented HTTP verb and the name
    # of the method, so treat it as a guide, not as a guarantee. The command line tool and the
    # MCP server use it to refuse writes in read-only mode and to ask before a send or a delete.
    #
    # @return [Symbol]
    def operation_risk(id)
      entry = REGISTRY[id] or return :unknown
      return RISK_BY_HAND[id] if RISK_BY_HAND.key?(id)

      namespace, method = id.split(".", 2)
      if entry.http == "GET" || method.start_with?("get") then :read
      elsif DELETE_START.match?(method) || DELETE_INSIDE.match?(method) then :delete
      elsif namespace != "import" && SEND_START.match?(method) then :send
      else :write
      end
    end

    # The rate limit a call counts against, nil when it counts against none. An operation
    # without its own limit, known or not, counts against the account limit.
    #
    # @return [RateLimit, nil]
    def operation_rate_limit(id)
      entry = REGISTRY[id]
      return nil if entry&.rate == :exempt

      entry&.rate || ACCOUNT_RATE_LIMIT
    end
  end
end
