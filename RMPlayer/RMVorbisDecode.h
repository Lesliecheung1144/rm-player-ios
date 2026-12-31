#ifndef RM_VORBIS_DECODE_H
#define RM_VORBIS_DECODE_H
#ifdef __cplusplus
extern "C" {
#endif
typedef struct RMVorbisDecoder RMVorbisDecoder;
RMVorbisDecoder *rm_vorbis_open(const unsigned char *data, int length,
                                int *outChannels, int *outSampleRate,
                                unsigned int *outTotalSamples);
int rm_vorbis_read(RMVorbisDecoder *decoder, short *outInterleaved,
                   int maxSamplesPerChannel);
void rm_vorbis_seek_start(RMVorbisDecoder *decoder);
int rm_vorbis_seek(RMVorbisDecoder *decoder, unsigned int sample);
void rm_vorbis_close(RMVorbisDecoder *decoder);
#ifdef __cplusplus
}
#endif
#endif
