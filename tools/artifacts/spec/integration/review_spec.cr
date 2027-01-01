require "../spec_helper"

# Helper to save an artifact for review integration tests.
def save_artifact_for_rev_integration(filename : String = "rev-test.csv") : Int64
  source = create_test_file(filename, "name,value\nfoo,42")
  number = seed_artifact(source, "Review test", "csv", "text/csv")
  GalaxyArtifacts::Database.get_artifact_by_number(1_i64, number).not_nil!.id
end

# Every column of an artifact's one row in a table, with what differs from one
# write to the next taken out.
private def row_columns(table : String, artifact_id : Int64) : Hash(String, String)
  columns = {} of String => String
  rows = 0
  GalaxyArtifacts::Database.open do |db|
    db.query("SELECT * FROM #{table} WHERE artifact_id = ?", artifact_id) do |rs|
      rs.each do
        rows += 1
        rs.column_names.each { |name| columns[name] = rs.read.inspect }
      end
    end
  end
  rows.should eq(1)

  columns.delete("id")
  columns.delete("artifact_id")
  ["created_at", "updated_at"].each do |name|
    columns[name] = columns[name].sub(/\A"\d{4}-\d\d-\d\d \d\d:\d\d:\d\d"\z/, "a time")
  end
  columns
end

describe "CLI review commands", tags: "integration" do
  # Other examples, here and in annotation_spec.cr, set rows up with these.
  describe "the rows `seed_annotation` and `seed_review` write" do
    it "are the ones `annotation create` and `review create` write" do
      written = save_artifact_for_rev_integration("rev-written.csv")
      seeded = save_artifact_for_rev_integration("rev-seeded.csv")
      number = GalaxyArtifacts::Database.list_artifacts(1_i64).first.number
      by_number = ["--ledger-session-id", "1", "--artifact", number.to_s]
      anchor = %({ "type": "line_range", "start_line": 1, "end_line": 2 })

      run_binary(
        ["annotation", "create"] + by_number,
        stdin: %({"anchor_data":#{anchor},"content":"Same note"}),
      )[:status].should eq(0)
      seed_annotation(seeded, "Same note", anchor)
      row_columns("artifact_annotations", seeded)
        .should eq(row_columns("artifact_annotations", written))

      run_binary(["review", "create"] + by_number)[:status].should eq(0)
      seed_review(seeded)
      row_columns("artifact_reviews", seeded)
        .should eq(row_columns("artifact_reviews", written))

      # Each annotation now names its own artifact's review.
      claimed = [written, seeded].map do |artifact_id|
        review = GalaxyArtifacts::Database.get_review(artifact_id, 1).not_nil!
        columns = row_columns("artifact_annotations", artifact_id)
        columns["artifact_review_id"].should eq(review.id.inspect)
        columns.reject("artifact_review_id")
      end
      claimed[1].should eq(claimed[0])
    end
  end

  describe "review create" do
    it "batches only the annotations not yet reviewed, and publishes the review" do
      artifact_id = save_artifact_for_rev_integration
      ["Fix error handling", "Add logging", "Refactor loop"].each do |content|
        seed_annotation(artifact_id, content)
      end
      id = ["--artifact-id", artifact_id.to_s]
      has_pending = -> do
        result = run_binary(["review", "has-pending"] + id)
        result[:status].should eq(0)
        parsed = JSON.parse(result[:output])
        {parsed["has_pending"].as_bool, parsed["count"].as_i}
      end

      has_pending.call.should eq({true, 3})

      with_recording_timeline do |record_holding|
        review = run_binary(["review", "create"] + id)
        review[:status].should eq(0)
        parsed = JSON.parse(review[:output])
        parsed["review"]["number"].as_i.should eq(1)
        parsed["annotation_count"].as_i.should eq(3)

        detail = {
          artifact_id:      artifact_id,
          artifact_number:  1,
          artifact_title:   "Review test",
          review_number:    1,
          annotation_count: 3,
        }.to_json
        record_holding.call("artifact.review:created").should eq(
          "record --ledger-session-id 1 --event-type artifact.review:created " \
          "--source galaxy-artifacts --detail-data-stdin #{detail}",
        )
      end

      has_pending.call.should eq({false, 0})

      repeated = run_binary(["review", "create"] + id)
      repeated[:status].should_not eq(0)
      repeated[:error].should contain("no unreviewed annotations")

      seed_annotation(artifact_id, "New finding")
      has_pending.call.should eq({true, 1})

      second = JSON.parse(run_binary(["review", "create"] + id)[:output])
      second["review"]["number"].as_i.should eq(2)
      second["annotation_count"].as_i.should eq(1)

      view = run_binary(["review", "view"] + id + ["1", "--json"])
      JSON.parse(view[:output])["annotations"].as_a.size.should eq(3)
    end

    it "errors when no unreviewed annotations" do
      artifact_id = save_artifact_for_rev_integration

      result = run_binary(
        ["review", "create", "--artifact-id", artifact_id.to_s],
      )

      result[:status].should_not eq(0)
      result[:error].should contain("no unreviewed annotations")
    end
  end

  describe "review list" do
    it "lists reviews in human-readable format" do
      artifact_id = save_artifact_for_rev_integration
      seed_annotation(artifact_id, "Note")
      seed_review(artifact_id)

      result = run_binary(
        ["review", "list", "--artifact-id", artifact_id.to_s],
      )

      result[:status].should eq(0)
      result[:output].should contain("1 total")
      result[:output].should contain("#1")
      result[:output].should contain("pending")
    end

    it "lists reviews in JSON format" do
      artifact_id = save_artifact_for_rev_integration
      seed_annotation(artifact_id, "Note")
      seed_review(artifact_id)

      result = run_binary(
        ["review", "list", "--artifact-id", artifact_id.to_s, "--json"],
      )

      result[:status].should eq(0)
      parsed = JSON.parse(result[:output])
      reviews = parsed["reviews"].as_a
      reviews.size.should eq(1)
      reviews[0]["number"].as_i.should eq(1)
      reviews[0]["annotation_count"].as_i.should eq(1)
    end

    it "shows empty message when no reviews" do
      artifact_id = save_artifact_for_rev_integration

      result = run_binary(
        ["review", "list", "--artifact-id", artifact_id.to_s],
      )

      result[:status].should eq(0)
      result[:output].should contain("No reviews")
    end
  end

  describe "review view" do
    it "shows review with annotations" do
      artifact_id = save_artifact_for_rev_integration
      seed_annotation(artifact_id, "View this")
      seed_review(artifact_id)

      result = run_binary(
        ["review", "view", "--artifact-id", artifact_id.to_s, "1"],
      )

      result[:status].should eq(0)
      result[:output].should contain("Review #1")
      result[:output].should contain("pending")
      result[:output].should contain("View this")
    end

    it "shows review in JSON format with artifact context" do
      artifact_id = save_artifact_for_rev_integration
      seed_annotation(artifact_id, "JSON view")
      seed_review(artifact_id)

      result = run_binary(
        ["review", "view", "--artifact-id", artifact_id.to_s, "1", "--json"],
      )

      result[:status].should eq(0)
      parsed = JSON.parse(result[:output])
      parsed["review"]["number"].as_i.should eq(1)
      parsed["artifact"]["title"].as_s.should eq("Review test")
      parsed["annotations"].as_a.size.should eq(1)
      parsed["annotations"][0]["content"].as_s.should eq("JSON view")
    end

    it "errors when review not found" do
      artifact_id = save_artifact_for_rev_integration

      result = run_binary(
        ["review", "view", "--artifact-id", artifact_id.to_s, "99"],
      )

      result[:status].should_not eq(0)
      result[:error].should contain("not found")
    end

    it "errors when number not provided" do
      artifact_id = save_artifact_for_rev_integration

      result = run_binary(
        ["review", "view", "--artifact-id", artifact_id.to_s],
      )

      result[:status].should_not eq(0)
      result[:error].should contain("review number is required")
    end
  end

  describe "review mark-reviewed" do
    it "marks review as reviewed, and --pending then leaves it out" do
      artifact_id = save_artifact_for_rev_integration
      seed_annotation(artifact_id, "Note")
      seed_review(artifact_id)

      result = run_binary(
        ["review", "mark-reviewed", "--artifact-id", artifact_id.to_s, "1"],
      )

      result[:status].should eq(0)
      parsed = JSON.parse(result[:output])
      parsed["review"]["reviewed_at"].as_s?.should_not be_nil

      pending = run_binary(
        ["review", "list", "--artifact-id", artifact_id.to_s, "--pending"],
      )

      pending[:status].should eq(0)
      pending[:output].should contain("No pending reviews")
    end

    it "errors when review not found" do
      artifact_id = save_artifact_for_rev_integration

      result = run_binary(
        ["review", "mark-reviewed", "--artifact-id", artifact_id.to_s, "99"],
      )

      result[:status].should_not eq(0)
      result[:error].should contain("not found")
    end
  end

  describe "review has-pending" do
    it "returns false when no annotations at all" do
      artifact_id = save_artifact_for_rev_integration

      result = run_binary(
        ["review", "has-pending", "--artifact-id", artifact_id.to_s],
      )

      result[:status].should eq(0)
      parsed = JSON.parse(result[:output])
      parsed["has_pending"].as_bool.should be_false
      parsed["count"].as_i.should eq(0)
    end
  end

  describe "review help" do
    it "shows review help" do
      result = run_binary(["review", "--help"])

      result[:status].should eq(0)
      result[:output].should contain("review")
      result[:output].should contain("create")
      result[:output].should contain("list")
      result[:output].should contain("view")
      result[:output].should contain("mark-reviewed")
      result[:output].should contain("has-pending")
    end
  end
end
