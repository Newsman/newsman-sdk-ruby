# frozen_string_literal: true

require_relative "cli_support"

# login, logout, profiles, the profile file, and doctor.
class CLIProfilesTest < Minitest::Test
  include CLITestSupport

  # Where the profile file of a test is: never in the real home folder.
  def path = File.join(tmp_path, "home", "config.json")

  def env = { "NEWSMAN_CONFIG" => path }

  def lists = mock_api.always { |_request| [{ "list_id" => 5 }, { "list_id" => 6 }] }

  def stored(file = path) = JSON.parse(File.read(file))

  def mode(file) = File.stat(file).mode & 0o777

  def store(file = path) = Newsman::CLI::ProfileStore.new(file)

  # -- newsman login -------------------------------------------------------------------------------

  test "login checks the token and saves the default profile" do
    api = lists
    run = cli(["login", "--token=#{TOKEN}"], env: env, api: api)

    assert_equal 0, run.code
    assert_equal "NewsMAN accepted the token (2 lists). Profile \"default\" saved in #{path}.\n", run.out
    assert_equal "list.all", last(api).operation
    assert_equal({ "default_profile" => "default",
                   "profiles" => { "default" => { "token" => TOKEN, "endpoint" => "", "read_only" => false } } },
                 stored)
  end

  test "login saves a named profile with an endpoint and read-only" do
    api = lists
    cli(["login", "--token=#{TOKEN}"], env: env, api: api)
    run = cli(["login", "--profile=shop", "--token=7-second", "--endpoint=https://eu.example.org/v2/", "--read-only",
               "--json"], env: env, api: api)

    assert_equal({ "profile" => "shop", "path" => path, "lists" => 2, "read_only" => true }, decoded(run.out))
    assert_equal "https://eu.example.org/v2/list/all", last(api).url
    assert_equal "default", stored["default_profile"]
    assert_equal({ "token" => "7-second", "endpoint" => "https://eu.example.org/v2/", "read_only" => true },
                 stored["profiles"]["shop"])
  end

  test "login makes a profile the default one with make-default" do
    api = lists
    cli(["login", "--token=#{TOKEN}"], env: env, api: api)
    cli(["login", "--profile=shop", "--token=7-second", "--make-default"], env: env, api: api)

    assert_equal "shop", store.default_name
  end

  test "login keeps the file private" do
    cli(["login", "--token=#{TOKEN}"], env: env, api: lists)

    assert_equal 0o600, mode(path)
    assert_equal 0o700, mode(File.dirname(path))
  end

  test "login keeps every folder it makes private and leaves no other file" do
    file = File.join(tmp_path, "a", "b", "config.json")
    cli(["login", "--token=#{TOKEN}"], env: { "NEWSMAN_CONFIG" => file }, api: lists)

    assert_equal 0o700, mode(File.join(tmp_path, "a"))
    assert_equal 0o700, mode(File.join(tmp_path, "a", "b"))
    assert_equal ["config.json"], Dir.children(File.join(tmp_path, "a", "b"))
  end

  test "login writes the file as the other tools do" do
    cli(["login", "--token=7-second", "--read-only"], env: env, api: lists)

    assert_equal <<~JSON, File.read(path)
      {
          "default_profile": "default",
          "profiles": {
              "default": {
                  "token": "7-second",
                  "endpoint": "",
                  "read_only": true
              }
          }
      }
    JSON
  end

  test "login reads the token from the standard input when it is piped" do
    run = cli(["login"], env: env, api: lists, stdin: "#{TOKEN}\n")

    assert_equal 0, run.code
    assert_equal "", run.err
    assert_equal TOKEN, store.get("default").token
  end

  test "login asks a person for the token" do
    run = cli(["login"], env: env, api: lists, stdin: "#{TOKEN}\n", interactive: true)

    assert_equal 0, run.code
    assert_includes run.err, "NewsMAN token (user id, a dash, the API key): "
    refute_includes run.out + run.err, TOKEN
  end

  test "login takes the token typed where the terminal hides the typing" do
    run = cli(["login"], env: env, api: lists, interactive: true, secret: TOKEN)

    assert_equal 0, run.code
    refute_includes run.out + run.err, TOKEN
    assert_equal TOKEN, stored["profiles"]["default"]["token"]
  end

  test "login saves nothing when NewsMAN refuses the token" do
    api = mock_api.reply_error(403, "Invalid API Key")
    run = cli(["login", "--token=#{TOKEN}"], env: env, api: api)

    assert_equal 3, run.code
    refute_path_exists path
  end

  test "login tries again when the first check of the token cannot connect" do
    api = mock_api.fail("down", connection_failed: true).always { |_request| [{ "list_id" => 5 }] }
    run = cli(["login", "--token=#{TOKEN}"], env: env, api: api)

    assert_equal 0, run.code
    assert_equal 2, api.requests.length
    assert_equal TOKEN, stored["profiles"]["default"]["token"]
  end

  test "login usage errors" do
    {
      "an invalid profile name" => [["login", "--profile=../x", "--token=#{TOKEN}"], "A profile name has letters"],
      "no token and no input" => [["login"], "No token was given."]
    }.each do |name, (argv, message)|
      run = cli(argv, env: env)

      assert_equal 2, run.code, name
      assert_includes run.err, message
      refute_path_exists path
    end
  end

  # -- saved profiles ------------------------------------------------------------------------------

  # The environment of a computer with two profiles: "default" and the read-only "shop".
  def saved
    api = lists
    cli(["login", "--token=#{TOKEN}"], env: env, api: api)
    cli(["login", "--profile=shop", "--token=7-second", "--endpoint=https://eu.example.org/v2/", "--read-only"],
        env: env, api: api)
    env
  end

  test "saved profiles are printed as a table without the tokens" do
    run = cli(["profiles"], env: saved)

    assert_equal 0, run.code
    assert_equal "   NAME     USER ID  MODE            ENDPOINT\n" \
                 "*  default  12345    read and write  https://api.newsman.app/v2/\n   " \
                 "shop     7        read-only       https://eu.example.org/v2/\n", run.out
    assert_includes run.err, "Saved in #{path}. * is the default profile."
    refute_includes run.out + run.err, "abcdef"
  end

  test "saved profiles are listed as JSON without the tokens" do
    run = cli(["profiles", "--json"], env: saved)

    assert_equal({ "path" => path, "profiles" => [
                   { "name" => "default", "default" => true, "user_id" => "12345", "read_only" => false,
                     "endpoint" => "https://api.newsman.app/v2/" },
                   { "name" => "shop", "default" => false, "user_id" => "7", "read_only" => true,
                     "endpoint" => "https://eu.example.org/v2/" }
                 ] }, decoded(run.out))
    refute_includes run.out, "second"
  end

  test "the default profile is used when there is no token in the environment" do
    environment = saved
    api = lists
    cli(["api", "list.all"], env: environment, api: api)

    assert_equal "Bearer #{TOKEN}", last(api).headers["authorization"]
  end

  test "profile beats the token in the environment and uses the endpoint of the profile" do
    environment = saved
    api = lists
    cli(["api", "list.all", "--profile=shop"], env: environment.merge("NEWSMAN_API_TOKEN" => "9-fromenv"), api: api)

    assert_equal "Bearer 7-second", last(api).headers["authorization"]
    assert_equal "https://eu.example.org/v2/list/all", last(api).url
  end

  test "NEWSMAN_PROFILE names the profile to use" do
    environment = saved
    api = lists
    cli(["api", "list.all"], env: environment.merge("NEWSMAN_PROFILE" => "shop"), api: api)

    assert_equal "Bearer 7-second", last(api).headers["authorization"]
  end

  test "a read-only profile refuses a write command" do
    run = cli(["subscribe", "5", "a@newsman.dev", "--profile=shop"], env: saved)

    assert_equal 7, run.code
    assert_empty run.api.requests
  end

  test "an unknown profile is an authentication error" do
    run = cli(["api", "list.all", "--profile=nope"], env: saved)

    assert_equal 3, run.code
    assert_includes run.err, 'There is no profile "nope". Run "newsman profiles", or "newsman login --profile=nope".'
  end

  test "logout removes the default profile, says the key stays valid, and another is the default" do
    run = cli(["logout"], env: saved)

    assert_equal 0, run.code
    assert_includes run.out, 'Profile "default" removed from this computer. The API key is still valid'
    assert_nil store.get("default")
    assert_equal "shop", store.default_name
  end

  test "logout of a profile that is gone is a usage error" do
    run = cli(["logout", "--profile=nope"], env: saved)

    assert_equal 2, run.code
    assert_includes run.err, 'There is no profile "nope".'
  end

  # -- the profile file ----------------------------------------------------------------------------

  test "the profile file is the one the other tools write: same place, same format" do
    paths = Newsman::CLI::ProfileStore

    assert_equal "/x/c.json", paths.default_path({ "NEWSMAN_CONFIG" => "/x/c.json", "HOME" => "/home/u" })
    assert_equal "/cfg/newsman/config.json", paths.default_path({ "XDG_CONFIG_HOME" => "/cfg/", "HOME" => "/home/u" })
    assert_equal "/home/u/.config/newsman/config.json", paths.default_path({ "HOME" => "/home/u" })
    assert_equal "C:\\Users\\u\\AppData\\Roaming/newsman/config.json",
                 paths.default_path({ "APPDATA" => "C:\\Users\\u\\AppData\\Roaming" })
    assert_nil paths.default_path({})

    # As PHP writes it: json_encode with JSON_PRETTY_PRINT.
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, <<~JSON)
      {
          "default_profile": "shop",
          "profiles": {
              "shop": {
                  "token": "7-second",
                  "endpoint": "",
                  "read_only": true
              },
              "broken": {
                  "endpoint": ""
              }
          }
      }
    JSON

    assert_equal "shop", store.default_name
    assert_equal({ "shop" => { "token" => "7-second", "endpoint" => "", "read_only" => true } },
                 store.all.transform_values(&:to_h))
  end

  test "the profile file written by PHP with a list for whole-number names is read" do
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path,
               '{"default_profile": "0", "profiles": [{"token": "7-second", "endpoint": "", "read_only": false}]}')

    assert_equal "0", store.default_name
    assert_equal "7-second", store.get("0").token
  end

  test "the profile file without a default profile uses the one named default" do
    [{}, { "default_profile" => "" }].each do |default|
      FileUtils.mkdir_p(File.dirname(path))
      profiles = { "shop" => { "token" => "7-second", "endpoint" => "", "read_only" => false } }
      File.write(path, JSON.generate(default.merge("profiles" => profiles)))

      assert_equal "default", store.default_name
    end
  end

  test "saving a second profile leaves the default one unless asked" do
    profiles = store
    profiles.set("shop", "7-first")
    profiles.set("blog", "8-second")

    assert_equal "shop", profiles.default_name

    profiles.set("blog", "8-second", make_default: true)

    assert_equal "blog", profiles.default_name
  end

  test "a profile never shows its token when it is inspected" do
    profiles = store
    profiles.set("shop", TOKEN)

    refute_includes profiles.get("shop").inspect, "abcdef"
    refute_includes profiles.inspect, "abcdef"
  end

  test "the profile file that is not JSON is a configuration error" do
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, "not json")
    run = cli(["profiles"], env: env)

    assert_equal 3, run.code
    assert_includes run.err, "The configuration file #{path} cannot be read as JSON."
  end

  test "the profile file needs a known place" do
    run = cli(["profiles"], env: {})

    assert_equal 3, run.code
    assert_includes run.err, "Set NEWSMAN_CONFIG to the path of the file."
  end

  test "the profile file is looked for under the home folder the program gives" do
    home = File.join(tmp_path, "person")
    file = "#{home}/.config/newsman/config.json"
    saved = cli(["login", "--token=#{TOKEN}"], env: {}, api: lists, home: home)

    assert_equal 0, saved.code
    assert_equal TOKEN, stored(file)["profiles"]["default"]["token"]

    api = lists
    # In place of the home folder the environment names.
    cli(["api", "list.all"], env: { "HOME" => File.join(tmp_path, "other") }, api: api, home: home)

    assert_equal "Bearer #{TOKEN}", last(api).headers["authorization"]
  end

  test "says so when no profile is saved" do
    run = cli(["profiles"], env: env)

    assert_equal "No profile is saved in #{path}. Run \"newsman login\".\n", run.out
  end

  # -- newsman doctor ------------------------------------------------------------------------------

  test "doctor reports every check as JSON without the token" do
    run = cli(["doctor", "--json"], env: TOKEN_ENV, api: lists)
    report = decoded(run.out)

    assert_equal 0, run.code
    assert report["ok"]
    assert_equal(%w[Ruby SDK Token Endpoint Mode NewsMAN], report["checks"].map { |check| check["name"] })
    assert_match(/\A\d+\.\d+\.\d+\S* \(3\.3 or above is needed\)\z/, report["checks"][0]["detail"])
    assert_equal "newsman-sdk-ruby #{Newsman::VERSION}, 212 API operations", report["checks"][1]["detail"]
    assert_equal "from the environment (NEWSMAN_API_TOKEN), user id 12345", report["checks"][2]["detail"]
    assert_match(/\Aaccepted the token: 2 lists, answer in \d+ ms\z/, report["checks"][5]["detail"])
    refute_includes run.out, "abcdef"
  end

  test "doctor measures the answer with the clock it is given" do
    now = 10.0
    clock = -> { now += 0.25 }
    run = cli(["doctor"], env: TOKEN_ENV, api: lists, clock: clock)

    assert_includes run.out, "ok    NewsMAN              accepted the token: 2 lists, answer in 250 ms\n"
  end

  test "doctor prints the checks for people" do
    run = cli(["doctor", "--read-only"], env: TOKEN_ENV, api: lists)

    assert_includes run.out, "ok    Mode                 read-only\n"
    assert_includes run.out, "ok    Endpoint             https://api.newsman.app/v2/\n"
  end

  test "doctor names the place a program that embeds the tool gives for its token" do
    run = cli(["doctor"], env: TOKEN_ENV.merge("NEWSMAN_TOKEN_SOURCE" => "the configuration of the application"),
                          api: lists)

    assert_includes run.out, "from the configuration of the application, user id 12345"
  end

  test "doctor fails when NewsMAN refuses the token" do
    api = mock_api.reply_error(403, "Invalid API Key")
    run = cli(["doctor"], env: TOKEN_ENV, api: api)

    assert_equal 3, run.code
    assert_includes run.out, "FAIL  NewsMAN              refused the token: Invalid API Key"
  end

  test "doctor fails with the API exit code for an API error and the network one for a fault" do
    refused = cli(["doctor", "--no-retry"], env: TOKEN_ENV,
                                            api: mock_api.reply_error(0, "Something is not right", status: 400))

    assert_equal 4, refused.code
    assert_includes refused.out, "FAIL  NewsMAN"

    down = cli(["doctor", "--no-retry"], env: TOKEN_ENV, api: mock_api.reply_error(0, "Out of order", status: 503))

    assert_equal 6, down.code
  end

  test "doctor fails with the network exit code when NewsMAN cannot be reached" do
    api = mock_api.fail("connect ECONNREFUSED", connection_failed: true)
    run = cli(["doctor", "--no-retry", "--json"], env: TOKEN_ENV, api: api)

    assert_equal 6, run.code
    refute decoded(run.out)["ok"]
  end

  test "doctor fails when there is no token and calls nothing" do
    run = cli(["doctor"], env: {})

    assert_equal 3, run.code
    assert_includes run.out, "FAIL  Token                No NewsMAN token is configured."
    assert_empty run.api.requests
  end
end
