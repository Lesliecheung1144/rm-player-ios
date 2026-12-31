#include "RMVorbisDecode.h"
#include <stdlib.h>
#include <string.h>
#define STB_VORBIS_NO_STDIO
#include "stb_vorbis.c"
struct RMVorbisDecoder {
    stb_vorbis *vorbis;
    unsigned char *data;
    int channels;
};
RMVorbisDecoder *rm_vorbis_open(const unsigned char *data, int length,
                                int *outChannels, int *outSampleRate,
                                unsigned int *outTotalSamples) {
    if (!data || length <= 0) return NULL;
    RMVorbisDecoder *decoder = calloc(1, sizeof(RMVorbisDecoder));
    if (!decoder) return NULL;
    decoder->data = malloc((size_t)length);
    if (!decoder->data) { free(decoder); return NULL; }
    memcpy(decoder->data, data, (size_t)length);
    int error = 0;
    decoder->vorbis = stb_vorbis_open_memory(decoder->data, length, &error, NULL);
    if (!decoder->vorbis) {
        free(decoder->data); free(decoder); return NULL;
    }
    stb_vorbis_info info = stb_vorbis_get_info(decoder->vorbis);
    decoder->channels = info.channels;
    if (outChannels) *outChannels = info.channels;
    if (outSampleRate) *outSampleRate = (int)info.sample_rate;
    if (outTotalSamples) {
        *outTotalSamples = stb_vorbis_stream_length_in_samples(decoder->vorbis);
    }
    return decoder;
}
int rm_vorbis_read(RMVorbisDecoder *decoder, short *outInterleaved,
                   int maxSamplesPerChannel) {
    if (!decoder || !decoder->vorbis || !outInterleaved ||
        maxSamplesPerChannel <= 0) return 0;
    return stb_vorbis_get_samples_short_interleaved(
        decoder->vorbis, decoder->channels, outInterleaved,
        maxSamplesPerChannel * decoder->channels);
}
void rm_vorbis_seek_start(RMVorbisDecoder *decoder) {
    if (decoder && decoder->vorbis) stb_vorbis_seek_start(decoder->vorbis);
}
int rm_vorbis_seek(RMVorbisDecoder *decoder, unsigned int sample) {
    if (!decoder || !decoder->vorbis) return 0;
    return stb_vorbis_seek(decoder->vorbis, sample);
}
void rm_vorbis_close(RMVorbisDecoder *decoder) {
    if (!decoder) return;
    if (decoder->vorbis) stb_vorbis_close(decoder->vorbis);
    free(decoder->data);
    free(decoder);
}
