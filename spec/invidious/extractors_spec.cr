require "../parsers_helper.cr"

Spectator.describe "extractors" do
  it "preserves search continuation tokens outside result sections" do
    initial_data = JSON.parse(<<-JSON).as_h
      {
        "contents": {
          "twoColumnSearchResultsRenderer": {
            "primaryContents": {
              "sectionListRenderer": {
                "contents": [
                  {"itemSectionRenderer": {"contents": []}},
                  {"continuationItemRenderer": {
                    "continuationEndpoint": {
                      "continuationCommand": {"token": "next-search-page"}
                    }
                  }}
                ]
              }
            }
          }
        }
      }
      JSON

    items, continuation = extract_items(initial_data)

    expect(items).to be_empty
    expect(continuation).to eq("next-search-page")
  end

  it "returns no continuation for the last search page" do
    initial_data = JSON.parse(<<-JSON).as_h
      {
        "contents": {
          "twoColumnSearchResultsRenderer": {
            "primaryContents": {
              "sectionListRenderer": {
                "contents": [{"itemSectionRenderer": {"contents": []}}]
              }
            }
          }
        }
      }
      JSON

    _, continuation = extract_items(initial_data)

    expect(continuation).to be_nil
  end

  it "parses lockupViewModel thumbnails without collectionThumbnailViewModel" do
    item = JSON.parse(<<-JSON)
      {
        "richItemRenderer": {
          "content": {
            "lockupViewModel": {
              "contentId": "PL1234567890",
              "contentImage": {
                "thumbnailViewModel": {
                  "image": {
                    "sources": [
                      {"url": "https://example.com/thumbnail.jpg"}
                    ]
                  },
                  "overlays": [
                    {
                      "thumbnailOverlayBadgeViewModel": {
                        "thumbnailBadges": [
                          {
                            "thumbnailBadgeViewModel": {
                              "text": "12 videos",
                              "badgeStyle": "THUMBNAIL_OVERLAY_BADGE_STYLE_DEFAULT"
                            }
                          }
                        ]
                      }
                    }
                  ]
                }
              },
              "metadata": {
                "lockupMetadataViewModel": {
                  "title": {
                    "content": "Playlist title"
                  }
                }
              }
            }
          }
        }
      }
      JSON

    playlist = parse_item(item).as(SearchPlaylist)

    expect(playlist.id).to eq("PL1234567890")
    expect(playlist.title).to eq("Playlist title")
    expect(playlist.thumbnail).to eq("https://example.com/thumbnail.jpg")
    expect(playlist.video_count).to eq(12)

    single = JSON.parse(item.to_json.sub("12 videos", "1 video"))
    expect(parse_item(single).as(SearchPlaylist).video_count).to eq(1)
  end

  it "parses a video lockupViewModel into a SearchVideo" do
    item = JSON.parse(<<-JSON)
      {
        "richItemRenderer": {
          "content": {
            "lockupViewModel": {
              "contentId": "BKWRjHQLg4E",
              "contentType": "LOCKUP_CONTENT_TYPE_VIDEO",
              "contentImage": {
                "thumbnailViewModel": {
                  "image": {
                    "sources": [
                      {"url": "https://example.com/thumbnail.jpg"}
                    ]
                  },
                  "overlays": [
                    {
                      "thumbnailBottomOverlayViewModel": {
                        "badges": [
                          {
                            "thumbnailBadgeViewModel": {
                              "text": "11:43",
                              "badgeStyle": "THUMBNAIL_OVERLAY_BADGE_STYLE_DEFAULT"
                            }
                          }
                        ]
                      }
                    }
                  ]
                }
              },
              "metadata": {
                "lockupMetadataViewModel": {
                  "title": {
                    "content": "Video title"
                  },
                  "metadata": {
                    "contentMetadataViewModel": {
                      "metadataRows": [
                        {
                          "metadataParts": [
                            {"text": {"content": "36K views"}},
                            {"text": {"content": "Tech & Reviews", "commandRuns": [{"onTap": {"innertubeCommand": {"browseEndpoint": {"browseId": "UC1234567890123456789012"}}}}]}},
                            {"text": {"content": "1 day ago"}}
                          ]
                        }
                      ]
                    }
                  }
                }
              }
            }
          }
        }
      }
      JSON

    video = parse_item(item).as(SearchVideo)

    expect(video.id).to eq("BKWRjHQLg4E")
    expect(video.title).to eq("Video title")
    expect(video.length_seconds).to eq(703)
    expect(video.views).to eq(36000)
    expect(video.author).to eq("Tech & Reviews")
    expect(video.ucid).to eq("UC1234567890123456789012")
  end

  it "reads collab metrics across rows with fundraiser and members-only badges" do
    item = JSON.parse(<<-JSON)
      {
        "lockupViewModel": {
          "contentId": "BKWRjHQLg4E", "contentType": "LOCKUP_CONTENT_TYPE_VIDEO",
          "contentImage": {"thumbnailViewModel": {"overlays": []}},
          "metadata": {"lockupMetadataViewModel": {
            "title": {"content": "Collaboration"},
            "metadata": {"contentMetadataViewModel": {"metadataRows": [
              {"badges": [{"badgeViewModel": {"badgeStyle": "BADGE_MEMBERS_ONLY"}}]},
              {},
              {"metadataParts": [{"text": {"content": "36K views"}}]},
              {"metadataParts": [{"text": {"content": "1 day ago"}}]}
            ]}}
          }}
        }
      }
      JSON

    video = parse_item(item).as(SearchVideo)
    expect(video.views).to eq(36000)
    expect(video.published).to be_close(Time.utc - 1.day, 1.second)
  end

  it "preserves a channel premiere with a narrow space before the meridiem" do
    item = JSON.parse(<<-JSON)
      {
        "lockupViewModel": {
          "contentId": "BKWRjHQLg4E", "contentType": "LOCKUP_CONTENT_TYPE_VIDEO",
          "contentImage": {"thumbnailViewModel": {"overlays": []}},
          "metadata": {"lockupMetadataViewModel": {
            "title": {"content": "Upcoming"},
            "metadata": {"contentMetadataViewModel": {"metadataRows": [
              {"metadataParts": [{"text": {"content": "Premieres 6/29/27, 9:00\u202FPM"}}]}
            ]}}
          }}
        }
      }
      JSON

    video = parse_item(item).as(SearchVideo)
    expect(video.premiere_timestamp).to eq(Time.local(2027, 6, 29, 21))
  end

  it "keeps live lockup videos live and preserves channel context" do
    item = JSON.parse(<<-JSON)
      {
        "lockupViewModel": {
          "contentId": "BKWRjHQLg4E", "contentType": "LOCKUP_CONTENT_TYPE_VIDEO",
          "contentImage": {"thumbnailViewModel": {"overlays": [{"thumbnailBottomOverlayViewModel": {"badges": [{"thumbnailBadgeViewModel": {"text": "LIVE"}}]}}]}},
          "metadata": {"lockupMetadataViewModel": {"title": {"content": "Live stream"}}}
        }
      }
      JSON
    video = parse_item(item, "Channel", "channel-id").as(SearchVideo)
    expect(video.badges.live_now?).to be_true
    expect(video.author).to eq("Channel")
    expect(video.ucid).to eq("channel-id")
    expect(video.length_seconds).to eq(0)
  end
end
