require "../spec_helper"

describe HTTP2::Priority do
  it "reads the field" do
    {
      "u=0"             => {0, false},
      "i"               => {3, true},
      "u=5, i"          => {5, true},
      "i=?0,u=7"        => {7, false},
      "u=1;x=2, i;y"    => {1, true},
      "u=1, u=2"        => {2, false},
      ""                => {3, false},
      "u=8, i=1, z=3"   => {3, false},
      "u=-1, u=1.5, U"  => {3, false},
      ",,=;"            => {3, false},
      "u=\x80, \xff, i" => {3, true},
    }.each do |value, expected|
      priority = HTTP2::Priority.parse(value)
      {priority.urgency, priority.incremental?}.should eq(expected)
    end
    # not a word from the client: nothing is known, so nothing is sent whole
    HTTP2::Priority.parse(nil).whole?.should be_false
    HTTP2::Priority.parse("u=3").whole?.should be_true
  end

  it "takes from a response what that says, and the rest from the client" do
    client = HTTP2::Priority.parse("u=5, i")
    client.with("u=1").should eq(HTTP2::Priority.new(1, true))
    client.with("i=?0").should eq(HTTP2::Priority.new(5, false))
    client.with("nonsense").should eq(client)
    HTTP2::Priority.new.with("u=1").should eq(HTTP2::Priority.new(1, nil))
  end
end
