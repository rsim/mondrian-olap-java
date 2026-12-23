# frozen_string_literal: true

module SqlCapture
  class SqlLogger
    include Java::MondrianRolap::RolapUtil::ExecuteQueryHook

    attr_reader :queries

    def initialize
      @queries = java.util.concurrent.CopyOnWriteArrayList.new
    end

    def onExecuteQuery(sql)
      @queries << sql
    end
  end

  # Captures all SQL executed during the block.
  # Returns an array of SQL strings.
  def capture_sql
    logger = SqlLogger.new
    previous_hook = Java::MondrianRolap::RolapUtil.getHook
    Java::MondrianRolap::RolapUtil.setHook(logger)
    begin
      yield
    ensure
      Java::MondrianRolap::RolapUtil.setHook(previous_hook)
    end
    logger.queries.to_a
  end

  # Matches Java BatchTestCase.assertQuerySql and assertQuerySqlOrNot.
  # Runs the query on a fresh schema, so the SQL is not served from a cache,
  # and finds the statement that contains all fragments. The fragments are
  # compared in lower case, without identifier quotes, without the N prefix of
  # SQL Server string literals and with collapsed whitespace, so they hold on
  # every driver. The statement must not contain the absent fragments. On MySQL
  # and Oracle the statement must also equal the Java pattern for that database.
  # With negative: true, no statement may match.
  def assert_query_sql(mdx, fragments:, absent: [], mysql: nil, oracle: nil, catalog: nil, role: nil,
                       negative: false)
    statements = capture_sql_on_fresh_connection(mdx, catalog, role)
    matches = statements.select do |sql|
      normalized = normalize_sql_fragment(sql)
      fragments.all? { |fragment| normalized.include?(normalize_sql_fragment(fragment)) } &&
        absent.none? { |fragment| normalized.include?(normalize_sql_fragment(fragment)) }
    end
    if negative
      assert_empty matches, "Forbidden query detected:\n#{matches.join("\n")}"
    else
      refute_empty matches, "Expected query with #{fragments.inspect} did not occur. Executed SQL:\n#{statements.join("\n")}"
      pattern = {"mysql" => mysql, "oracle" => oracle}[MONDRIAN_DRIVER]
      if pattern
        assert_includes matches.map { |sql| normalize_sql_pattern(sql) }, normalize_sql_pattern(pattern),
          "Executed SQL:\n#{matches.join("\n")}"
      end
    end
  end

  def capture_sql_on_fresh_connection(mdx, catalog, role = nil)
    params = catalog ? CONNECTION_PARAMS.except(:catalog).merge(catalog_content: catalog) : CONNECTION_PARAMS
    with_fresh_connection(params) do |olap|
      olap.role_name = role if role
      capture_sql { olap.execute(mdx) }
    end
  end

  def normalize_sql_fragment(sql)
    sql.downcase.delete('"`').gsub(/(?<![\w'])n'/, "'").gsub(/\s+/, " ").strip
  end

  # Matches the quote handling of Java BatchTestCase.replaceQuotes.
  def normalize_sql_pattern(sql)
    sql.tr("`'", '""').gsub(/\s+/, " ").strip
  end
end
