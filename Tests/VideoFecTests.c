// Exercise the real video queue and parity codec in memory, without a host.
#include "Limelight-internal.h"

enum { dataCount = 4, parityCount = 1, packetSize = 64, wireSize = MAX_RTP_HEADER_SIZE + packetSize };
int AppVersionQuad[4] = {7, 1, 431, -1};
STREAM_CONFIGURATION StreamConfig = {.packetSize = packetSize};
CONNECTION_LISTENER_CALLBACKS ListenerCallbacks;
static unsigned delivered;
static unsigned reports;

// Platform.h disables assert in Release. Keep regression checks active there too.
#define CHECK(condition) do { if (!(condition)) { \
    fprintf(stderr, "Video FEC check failed at line %d: %s\n", __LINE__, #condition); \
    exit(1); \
} } while (0)

uint64_t PltGetMillis(void) { return 1; }
void connectionSawFrame(uint32_t frame) { CHECK(frame == 1); }
void notifyFrameLost(unsigned int frame, bool speculative) {
    fprintf(stderr, "Unexpected loss of frame %u (speculative=%d)\n", frame, speculative);
    exit(1);
}
void connectionSendFrameFecStatus(PSS_FRAME_FEC_STATUS status) {
    CHECK(BE16(status->receivedDataPackets) == dataCount - 1);
    CHECK(BE16(status->receivedParityPackets) == 1);
    reports++;
}

void queueRtpPacket(PRTPV_QUEUE_ENTRY entry) {
    CHECK(!entry->isParity && entry->packet->sequenceNumber == delivered);
    uint8_t *bytes = (uint8_t *)entry->packet;
    for (unsigned j = MAX_RTP_HEADER_SIZE + sizeof(NV_VIDEO_PACKET); j < wireSize; j++) {
        CHECK(bytes[j] == (uint8_t)(delivered * 17 + j));
    }
    delivered++;
    free(entry->packet);
}

static void checkFrame(int missing) {
    RTP_VIDEO_QUEUE queue;
    RtpvInitializeQueue(&queue);
    delivered = reports = 0;
    uint8_t *packets[dataCount + parityCount];
    for (int i = 0; i < dataCount + parityCount; i++) {
        // The receive queue owns each allocation, including its trailing list entry.
        packets[i] = calloc(1, wireSize + sizeof(RTPV_QUEUE_ENTRY));
        CHECK(packets[i]);
        PNV_VIDEO_PACKET video = (PNV_VIDEO_PACKET)(packets[i] + MAX_RTP_HEADER_SIZE);
        video->flags = FLAG_CONTAINS_PIC_DATA;
        if (i == 0) video->flags |= FLAG_SOF;
        if (i == dataCount - 1) video->flags |= FLAG_EOF;
        for (unsigned j = MAX_RTP_HEADER_SIZE + sizeof(*video); j < wireSize; j++) {
            packets[i][j] = (uint8_t)(i * 17 + j);
        }
    }
    reed_solomon *rs = reed_solomon_new(dataCount, parityCount);
    CHECK(rs && reed_solomon_encode(rs, packets, dataCount + parityCount, wireSize) == 0);
    reed_solomon_release(rs);
    for (int i = 0; i < dataCount + parityCount; i++) {
        if (i == dataCount) {
            // A complete frame must already be delivered before the first parity
            // packet arrives. A real missing packet must wait for that parity.
            CHECK(delivered == (missing < 0 ? dataCount : 0));
        }
        if (i == missing || (i == dataCount && missing < 0)) {
            free(packets[i]);
            continue;
        }
        PRTP_PACKET rtp = (PRTP_PACKET)packets[i];
        rtp->header = FLAG_EXTENSION;
        rtp->sequenceNumber = i;
        PNV_VIDEO_PACKET video = (PNV_VIDEO_PACKET)(packets[i] + MAX_RTP_HEADER_SIZE);
        video->frameIndex = 1;
        const unsigned parityPercent = 100 * parityCount / dataCount;
        video->fecInfo = (dataCount << 22) | (i << 12) | (parityPercent << 4);
        PRTPV_QUEUE_ENTRY entry = (PRTPV_QUEUE_ENTRY)(packets[i] + wireSize);
        CHECK(RtpvAddPacket(&queue, rtp, wireSize, entry) == RTPF_RET_QUEUED);
    }
    CHECK(delivered == dataCount && reports == (missing < 0 ? 0 : 1));
    RtpvCleanupQueue(&queue);
}

int main(void) {
    checkFrame(-1);
    for (int missing = 0; missing < dataCount; missing++) checkFrame(missing);
    puts("Video FEC OK: immediate delivery and recovery of each single loss");
    return 0;
}
