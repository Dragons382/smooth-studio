#import <Cocoa/Cocoa.h>
#import <ServiceManagement/ServiceManagement.h>
#import <CoreAudio/CoreAudio.h>
#import <CoreAudio/AudioHardwareTapping.h>
#import <CoreAudio/CATapDescription.h>
#include <math.h>
#include <stdatomic.h>
#include <unistd.h>
#include <stdio.h>
#include <mach/mach_time.h>
#include <sys/sysctl.h>
#include "EarTuner.h"

typedef struct { double b0,b1,b2,a1,a2,z1,z2; } Biquad;
typedef struct {
  Biquad eq[2][6];
  double rate, envelope, lift, limiter, preamp, alpha, release, low[2];
  int mode;
  double warmMix, clarityMix, knobSmooth;
  double bassLo[2], bassHi[2], bassEnv[2], harmonicDC[2], harmonicLP[2];
  double bassLoA[2], bassHiA[2], bassEnvA, dcA, harmA;
  double sideLow, sideHigh, sideLowA, sideHighA;
  double apCoef,apState, bass2DC,bass3DC,bassHarmLP;
  double bassTune,voiceTune,spaceTune,tuneAlpha,detailTune;
  Biquad maskBody,maskPresence[2],bridgeEq;
  double bridgeTune;
  double maskBodyPower,maskPresencePower,maskGain,maskPowerA,maskGainA,maskTune;
  double attackLow[2],attackBand[2],attackFast[2],attackSlow[2],attackGain[2],attackLoA,attackHiA,fastA,slowA,gainA;
  _Atomic unsigned long callbacks, frames;
  _Atomic int fault, signal;
} Engine;
static Engine tuner;                                     // the Classic sound (mode 8)
static _Atomic int warmthPct=75, clarityPct=85;
static _Atomic int bassPct=15,voicePct=119,spacePct=114,detailPct=0,maskPct=0,bridgePct=100;
static double clockNanos, expectedSample;
static BOOL sampleKnown, overloadListener;
static _Atomic unsigned int maxBudgetPermille, deadlineMiss, sampleGaps, deviceOverloads;
static AudioObjectPropertyAddress overloadAddr={kAudioDeviceProcessorOverload,kAudioObjectPropertyScopeGlobal,kAudioObjectPropertyElementMain};
static OSStatus overListener(AudioObjectID id,UInt32 count,const AudioObjectPropertyAddress *pa,void *ctx){
 atomic_fetch_add_explicit(&deviceOverloads,1,memory_order_relaxed);return noErr;
}
static AudioObjectID tap=0, aggregate=0, speaker=0;
static AudioDeviceIOProcID proc=NULL;
static BOOL started=NO;
// Small chunks keep voices in step with the picture. The default of 512 frames made the
// trip through this app about 25 ms long; 128 makes it about 8 ms.
enum { CHUNK_MIN=128, CHUNK_MAX=512 };
static UInt32 chunk=CHUNK_MIN;
static _Atomic int routeTenths;                          // measured trip in tenths of a ms
static void setChunk(UInt32 n){
 chunk=n;AudioObjectPropertyAddress a={kAudioDevicePropertyBufferFrameSize,kAudioObjectPropertyScopeGlobal,kAudioObjectPropertyElementMain};
 if(aggregate)AudioObjectSetPropertyData(aggregate,&a,0,NULL,sizeof n,&n);   // if refused, the default still works
}

static Biquad makePeak(double rate,double hz,double db,double q) {
  double A=pow(10,db/40), w=2*M_PI*hz/rate, s=sin(w)/(2*q), c=cos(w), a0=1+s/A;
  return (Biquad){(1+s*A)/a0,-2*c/a0,(1-s*A)/a0,-2*c/a0,(1-s/A)/a0,0,0};
}
static Biquad makeBand(double rate,double hz,double q){
 double w=2*M_PI*hz/rate,a=sin(w)/(2*q),d=1+a;
 return (Biquad){a/d,0,-a/d,-2*cos(w)/d,(1-a)/d,0,0};
}
static double step(Biquad *b,double x) {
  double y=b->b0*x+b->z1;
  b->z1=b->b1*x-b->a1*y+b->z2;
  b->z2=b->b2*x-b->a2*y;
  if(fabs(b->z1)<1e-24)b->z1=0;
  if(fabs(b->z2)<1e-24)b->z2=0;
  if(!isfinite(y)){ b->z1=b->z2=0; return 0; }
  return y;
}
static void setupDSP(Engine *e,double rate,int mode) {
  memset(e,0,sizeof(*e)); e->rate=rate;
  e->preamp=pow(10,-3.5/20); e->limiter=1;
  e->alpha=1-exp(-2*M_PI*175/rate);
  e->release=1-exp(-1.0/(0.08*rate));
  e->mode=mode;
  if(mode==6||mode==7||mode==8){
    // Mid (L+R) and Side (L-R): independent filters. No synthetic reverb,
    // pitch effects, bass harmonics or signal-dependent stereo movement.
    e->preamp=1.;
    const double hz[2][6]={{60,260,550,2250,4200,9000},{60,240,800,2000,4400,9000}};
    const double db[2][6]={{-1.2,1.25,1.65,-2.15,1.3,-.6},{-1.2,-.8,1.0,1.5,2.3,-.5}};
    const double q[2][6]={{.8,.95,1.05,1.15,1.1,.85},{.8,.85,.9,.9,.85,.85}};
    for(int c=0;c<2;c++)for(int k=0;k<6;k++)e->eq[c][k]=makePeak(rate,hz[c][k],db[c][k],q[c][k]);
    if(mode==7||mode==8){
      e->eq[0][0]=makePeak(rate,60,-1.3,.8);
      e->eq[0][1]=makePeak(rate,220,1.2,.9);
      e->eq[0][2]=makePeak(rate,580,1.35,1.05);
      e->eq[0][3]=makePeak(rate,2000,-.8,1.1);
      e->eq[0][4]=makePeak(rate,3700,2.1,1.1);
      e->eq[0][5]=makePeak(rate,9500,.4,.85);
      e->eq[1][2]=makePeak(rate,800,1.4,.9);
      e->eq[1][3]=makePeak(rate,2200,1.8,.9);
      e->eq[1][4]=makePeak(rate,4500,2.0,.85);
      e->bassLoA[0]=1-exp(-2*M_PI*90/rate);
      e->bassHiA[0]=1-exp(-2*M_PI*35/rate);
      e->bassEnvA=1-exp(-1.0/(.045*rate));
      e->dcA=1-exp(-2*M_PI*80/rate);
      e->harmA=1-exp(-2*M_PI*330/rate);
      e->sideLowA=1-exp(-2*M_PI*330/rate);
      e->sideHighA=1-exp(-2*M_PI*6500/rate);
      double t=tan(M_PI*1350/rate);e->apCoef=(t-1)/(t+1);
      e->bassTune=mode==8?atomic_load(&bassPct)/100.0:1.;e->voiceTune=mode==8?atomic_load(&voicePct)/100.0:1.;e->spaceTune=mode==8?atomic_load(&spacePct)/100.0:1.;e->tuneAlpha=1-exp(-1.0/(.08*rate));
      e->detailTune=mode==8?atomic_load(&detailPct)/100.0:0.;
      e->attackLoA=1-exp(-2*M_PI*1250/rate);
      e->attackHiA=1-exp(-2*M_PI*5600/rate);
      e->fastA=1-exp(-1.0/(.0025*rate));
      e->slowA=1-exp(-1.0/(.055*rate));
      e->gainA=1-exp(-1.0/(.007*rate));
      e->maskBody=makeBand(rate,320,1.);
      e->maskPresence[0]=makeBand(rate,2500,1.2);
      e->maskPresence[1]=makeBand(rate,2500,1.2);
      e->maskPowerA=1-exp(-1.0/(.045*rate));
      e->maskGainA=1-exp(-1.0/(.16*rate));
      e->maskTune=mode==8?atomic_load(&maskPct)/100.0:0.;
      e->bridgeEq=makePeak(rate,1550,2.5,1.1);
      e->bridgeTune=mode==8?atomic_load(&bridgePct)/100.0:0.;
    }
    return;
  }
  if(mode==5){
    e->preamp=1.0;
    for(int c=0;c<2;c++){
      e->eq[c][0]=makePeak(rate,60,-.9,.8);
      e->eq[c][1]=makePeak(rate,400,.2,.8);
      e->eq[c][2]=makePeak(rate,2400,-2.6,.8);
      e->eq[c][3]=makePeak(rate,15000,-.9,.8);
    }
    return;
  }
  if(mode>=2){
    e->preamp=pow(10,(mode==4?-4.5:mode==3?-2.6:-3.5)/20);
    double lower[]={32,58},upper[]={62,104};
    for(int i=0;i<2;i++){
      e->bassLoA[i]=1-exp(-2*M_PI*upper[i]/rate);
      e->bassHiA[i]=1-exp(-2*M_PI*lower[i]/rate);
    }
    e->bassEnvA=1-exp(-1.0/(.06*rate));
    e->dcA=1-exp(-2*M_PI*78/rate);
    e->harmA=1-exp(-2*M_PI*320/rate);
    e->sideLowA=1-exp(-2*M_PI*280/rate);
    e->sideHighA=1-exp(-2*M_PI*6500/rate);
  }
  e->warmMix=atomic_load(&warmthPct)/100.0;e->clarityMix=atomic_load(&clarityPct)/100.0;
  e->knobSmooth=1-exp(-1.0/(.05*rate));
  for(int c=0;c<2;c++){
   e->eq[c][0]=makePeak(rate,135,mode==1?2.2:mode==2?1.5:mode==3?.6:1.8,.9);
   e->eq[c][1]=makePeak(rate,360,mode==2?-1.8:mode==3?-3.2:-2.8,.85);
   e->eq[c][2]=makePeak(rate,mode>=2?1850:2200,mode==2?2.6:mode==3?2.4:1.6,.9);
   e->eq[c][3]=makePeak(rate,7200,.7,.75);
   if(mode==4){
      e->eq[c][0]=makePeak(rate,170,4.0,.85);
      e->eq[c][1]=makePeak(rate,410,-5.1,.8);
      e->eq[c][2]=makePeak(rate,2350,4.5,.8);
      e->eq[c][3]=makePeak(rate,6800,1.8,.75);
   }
  }
}
// Under sustained tones the fast and slow envelopes converge; only
// a bounded upper-mid transient residual is added. No noise gate or auto-volume.
static double microdetail(Engine *e,int c,double x){
  e->attackLow[c]+=e->attackLoA*(x-e->attackLow[c]);
  e->attackBand[c]+=e->attackHiA*(x-e->attackLow[c]-e->attackBand[c]);
  double band=e->attackBand[c],a=fabs(band);
  e->attackFast[c]+=e->fastA*(a-e->attackFast[c]);
  e->attackSlow[c]+=e->slowA*(a-e->attackSlow[c]);
  double contrast=fmax(0.,fmin(1.,(e->attackFast[c]-e->attackSlow[c])/(.018+e->attackSlow[c])));
  e->attackGain[c]+=e->gainA*(contrast-e->attackGain[c]);
  double extra=e->detailTune*(c?.42:.30)*e->attackGain[c]*band;
  return x+fmax(-.035,fmin(.035,extra));
}
// Separate the center's dominant low-mid masking band from the presence
// band. If real presence energy coexists with a much stronger low-mid
// component, subtract a small phase-coherent low-mid residual only.
// The side signal and the existing bass harmonic generator are unchanged.
static double adaptiveSeparation(Engine *e,double m){
  double body=step(&e->maskBody,m);
  double p=step(&e->maskPresence[0],m);p=step(&e->maskPresence[1],p);
  e->maskBodyPower+=e->maskPowerA*(body*body-e->maskBodyPower);
  e->maskPresencePower+=e->maskPowerA*(p*p-e->maskPresencePower);
  double pp=e->maskPresencePower,bp=e->maskBodyPower;
  double presence=pp/(pp+.00065);
  double dominance=fmax(0.,fmin(1.,(bp/(pp+.0001)-2.)/8.));
  double target=.19*presence*dominance;
  e->maskGain+=e->maskGainA*(target-e->maskGain);
  return m-e->maskTune*e->maskGain*body;
}
static void render(Engine *e,float left,float right,float *outL,float *outR) {
  double x[2]={isfinite(left)?left:0,isfinite(right)?right:0};
  if(e->mode==6||e->mode==7||e->mode==8){
    double m=.5*(x[0]+x[1]), side=.5*(x[0]-x[1]);
    if(e->mode==8){
      e->bassTune+=e->tuneAlpha*(atomic_load_explicit(&bassPct,memory_order_relaxed)/100.0-e->bassTune);
      e->voiceTune+=e->tuneAlpha*(atomic_load_explicit(&voicePct,memory_order_relaxed)/100.0-e->voiceTune);
      e->spaceTune+=e->tuneAlpha*(atomic_load_explicit(&spacePct,memory_order_relaxed)/100.0-e->spaceTune);
      e->detailTune+=e->tuneAlpha*(atomic_load_explicit(&detailPct,memory_order_relaxed)/100.0-e->detailTune);
      e->maskTune+=e->tuneAlpha*(atomic_load_explicit(&maskPct,memory_order_relaxed)/100.0-e->maskTune);
      e->bridgeTune+=e->tuneAlpha*(atomic_load_explicit(&bridgePct,memory_order_relaxed)/100.0-e->bridgeTune);
      for(int i=0;i<6;i++){
        double zm=step(&e->eq[0][i],m),zs=step(&e->eq[1][i],side);
        m=(i>=1&&i<=4)?m+e->voiceTune*(zm-m):zm;
        side=(i>=2&&i<=4)?side+e->spaceTune*(zs-side):zs;
      }
    }else for(int i=0;i<6;i++){m=step(&e->eq[0][i],m);side=step(&e->eq[1][i],side);}
    if(e->mode==7||e->mode==8){
      double mid=.5*(x[0]+x[1]);
      // Missing-fundamental translation: softly bounded harmonics derived
      // only from the low center band; no sub-bass boost.
      e->bassLo[0]+=e->bassLoA[0]*(mid-e->bassLo[0]);
      e->bassHi[0]+=e->bassHiA[0]*(e->bassLo[0]-e->bassHi[0]);
      double z=e->bassLo[0]-e->bassHi[0];
      double az=fabs(z);
      e->bassEnv[0]=fmax(az,e->bassEnv[0]+e->bassEnvA*(az-e->bassEnv[0]));
      double den=e->bassEnv[0]+.035;
      double h2=z*z/den;
      double h3=z*z*z/(den*den);
      e->bass2DC+=e->dcA*(h2-e->bass2DC);
      e->bass3DC+=e->dcA*(h3-e->bass3DC);
      double h=.42*(h2-e->bass2DC)+.18*(h3-e->bass3DC);
      e->bassHarmLP+=e->harmA*(h-e->bassHarmLP);
      m+=fmax(-.037,fmin(.037,e->bassTune*e->bassHarmLP));
      // Spatial expansion only in the existing side signal. The mono
      // channel remains independent, with no decorrelated vocal copy.
      e->sideLow+=e->sideLowA*(side-e->sideLow);
      e->sideHigh+=e->sideHighA*((side-e->sideLow)-e->sideHigh);
      double band=e->sideHigh;
      double ap=e->apCoef*band+e->apState;
      e->apState=band-e->apCoef*ap;
      side+=e->spaceTune*(.40*band+.23*ap);
    }
    if(e->mode==8){m=adaptiveSeparation(e,m);double bridged=step(&e->bridgeEq,m);m+=e->bridgeTune*(bridged-m);m=microdetail(e,0,m);side=microdetail(e,1,side);}
    x[0]=m+side;x[1]=m-side;
    double p=fmax(fabs(x[0]),fabs(x[1]));
    double wanted=p>.98?.98/p:1.;
    e->limiter=wanted<e->limiter?wanted:e->limiter+(wanted-e->limiter)*e->release;
    *outL=(float)(x[0]*e->limiter);*outR=(float)(x[1]*e->limiter);
    return;
  }
  if(e->mode==5){
    // Pure linear EQ: no pumping, widening, harmonic synthesis or fixed attenuation.
    for(int c=0;c<2;c++)for(int i=0;i<4;i++)x[c]=step(&e->eq[c][i],x[c]);
    double p=fmax(fabs(x[0]),fabs(x[1]));
    double wanted=p>.98?.98/p:1.;
    e->limiter=wanted<e->limiter?wanted:e->limiter+(wanted-e->limiter)*e->release;
    *outL=(float)(x[0]*e->limiter); *outR=(float)(x[1]*e->limiter);
    return;
  }
  double peak=fmax(fabs(x[0]),fabs(x[1]));
  e->envelope=peak>e->envelope?peak:e->envelope+(peak-e->envelope)*e->release;
  // Gentle bass body for quiet passages; fades away on louder transients.
  double target=e->mode>=3?0:.09*fmax(0,1-e->envelope/.45);
  e->lift+=(target-e->lift)*e->release;
  if(e->mode==4){
    e->warmMix+=e->knobSmooth*(atomic_load_explicit(&warmthPct,memory_order_relaxed)/100.0-e->warmMix);
    e->clarityMix+=e->knobSmooth*(atomic_load_explicit(&clarityPct,memory_order_relaxed)/100.0-e->clarityMix);
  }
  for(int c=0;c<2;c++){
    double y=x[c]*e->preamp;
    for(int i=0;i<4;i++){
      double z=step(&e->eq[c][i],y);
      y=e->mode==4?y+(i==0?e->warmMix:e->clarityMix)*(z-y):z;
    }
    e->low[c]+=e->alpha*(y-e->low[c]);
    x[c]=y+e->lift*e->low[c];
  }
  if(e->mode>=2){
    // Independently written virtual bass: split low-frequency center signal,
    // generate bounded even harmonics, discard DC and excess high frequencies.
    double center=.5*(left+right);
    if(!isfinite(center))center=0;
    center=fmax(-1,fmin(1,center));
    double harm=0;
    for(int i=0;i<2;i++){
      e->bassLo[i]+=e->bassLoA[i]*(center-e->bassLo[i]);
      e->bassHi[i]+=e->bassHiA[i]*(e->bassLo[i]-e->bassHi[i]);
      double z=e->bassLo[i]-e->bassHi[i];
      e->bassEnv[i]=fmax(fabs(z),e->bassEnv[i]+(fabs(z)-e->bassEnv[i])*e->bassEnvA);
      double h=(z*z)/(e->mode>=3?.30:(.10+e->bassEnv[i]));
      e->harmonicDC[i]+=e->dcA*(h-e->harmonicDC[i]);
      e->harmonicLP[i]+=e->harmA*(h-e->harmonicDC[i]-e->harmonicLP[i]);
      harm+=(e->mode>=3?(i==0?.18:.12):(i==0?.34:.23))*e->harmonicLP[i];
    }
    // Small signal-adaptive mix; no extra fundamental or large woofer boost.
    double hcap=e->mode>=3?.020:.045; harm=fmax(-hcap,fmin(hcap,harm));
    double side=.5*(x[0]-x[1]);
    e->sideLow+=e->sideLowA*(side-e->sideLow);
    e->sideHigh+=e->sideHighA*((side-e->sideLow)-e->sideHigh);
    double width=(e->mode>=3?.08:.16)*e->sideHigh;
    x[0]+=harm+width; x[1]+=harm-width;
  }
  // Linked stereo peak ceiling with quick reduction and gradual recovery.
  double p=fmax(fabs(x[0]),fabs(x[1]));
  double wanted=p>.89?.89/p:1;
  if(wanted<e->limiter)e->limiter=wanted;
  else e->limiter+=(wanted-e->limiter)*e->release;
  *outL=(float)fmax(-.89,fmin(.89,x[0]*e->limiter));
  *outR=(float)fmax(-.89,fmin(.89,x[1]*e->limiter));
}
static int selftest(void) {
  for(int mode=0;mode<5;mode++)for(int ri=0;ri<2;ri++){
    Engine e; double rate=ri?44100:48000; setupDSP(&e,rate,mode);
    double peak=0; float l,r;
    for(int i=0;i<(int)rate*2;i++){
      double t=i/rate; float x=(float)(.5*sin(2*M_PI*135*t)+.5*sin(2*M_PI*2200*t));
      render(&e,x,-x,&l,&r);
      if(!isfinite(l)||!isfinite(r)||fabs(l)>.890001||fabs(r)>.890001||fabs(l+r)>1e-6)return 1;
      peak=fmax(peak,fabs(l));
    }
    render(&e,NAN,INFINITY,&l,&r);
    if(!isfinite(l)||!isfinite(r))return 2;
    printf("PASS mode=%d rate=%.0f peak=%.6f finite and stereo-symmetric\n",mode,rate,peak);
  }
  // A centered, low-level synthetic 65 Hz tone should generate 130 Hz
  // energy in immersive mode, with no left/right disparity or clipping.
  Engine e; setupDSP(&e,48000,2);
  double s2=0,c2=0, fundamentalS=0,fundamentalC=0;
  for(int i=0;i<96000;i++){
    double t=i/48000.; float x=.35*sin(2*M_PI*65*t),l,r;
    render(&e,x,x,&l,&r);
    if(!isfinite(l)||fabs(l-r)>1e-6||fabs(l)>.890001)return 3;
    if(i>=48000){s2+=l*sin(2*M_PI*130*t);c2+=l*cos(2*M_PI*130*t);
      fundamentalS+=l*sin(2*M_PI*65*t);fundamentalC+=l*cos(2*M_PI*65*t);}
  }
  double harmonic=2*hypot(s2,c2)/48000, fundamental=2*hypot(fundamentalS,fundamentalC)/48000;
  if(harmonic<.001||harmonic>.045||fundamental<.02)return 4;
  printf("PASS virtual bass: 65 Hz fundamental %.6f, 130 Hz harmonic %.6f; centered stereo preserved\n",fundamental,harmonic);
  // Stress-test all profiles with full-scale random transients.
  unsigned seed=12345;
  for(int mode=0;mode<5;mode++){
    setupDSP(&e,48000,mode);
    for(int i=0;i<200000;i++){
      seed=1664525u*seed+1013904223u;float l=(float)((double)seed/2147483648.0-1);
      seed=1664525u*seed+1013904223u;float r=(float)((double)seed/2147483648.0-1),a,b;
      render(&e,l,r,&a,&b);
      if(!isfinite(a)||!isfinite(b)||fabs(a)>.890001||fabs(b)>.890001)return 5;
    }
  }
  printf("PASS 1000000 full-scale stereo stress samples within peak limit\n");
  // Compare compression on the same loud synthetic mix, without playback.
  for(int mode=2;mode<=3;mode++){
    setupDSP(&e,48000,mode);
    unsigned long limited=0;
    double minGain=1;
    for(int i=0;i<96000;i++){
      double t=i/48000.;float x=(float)(.48*sin(2*M_PI*135*t)+.48*sin(2*M_PI*1850*t)),a,b;
      render(&e,x,x,&a,&b);
      if(e.limiter<.995)limited++;
      minGain=fmin(minGain,e.limiter);
    }
    printf("PUMP CHECK mode=%d limited_fraction=%.5f minimum_gain=%.5f\n",mode,limited/96000.,minGain);
    if(mode==3&&limited>960)return 6;
  }
  for(int strength=0;strength<=100;strength+=100){
    atomic_store(&warmthPct,strength);atomic_store(&clarityPct,strength);
    setupDSP(&e,48000,4);
    for(int i=0;i<96000;i++){
      double t=i/48000.;float a,b,x=(float)(.5*sin(2*M_PI*170*t)+.5*sin(2*M_PI*2350*t));
      render(&e,x,-x,&a,&b);
      if(!isfinite(a)||!isfinite(b)||fabs(a)>.890001||fabs(b)>.890001)return 7;
    }
  }
  printf("PASS Front Row 0%% and 100%% control bounds\n");
  for(int ri=0;ri<2;ri++){
    double rate=ri?44100.:48000.;
    double hz[]={60,400,1000,2400,15000}; double actual[5];
    for(int k=0;k<5;k++){
      setupDSP(&e,rate,5);
      double in=0,out=0;
      for(int i=0;i<(int)(rate*2);i++){
       float a,b,x=.25*sin(2*M_PI*hz[k]*i/rate);
       render(&e,x,x,&a,&b);
       if(!isfinite(a)||fabs(a-b)>1e-6||fabs(a)>.980001)return 8;
       if(i>=rate){in+=x*x;out+=a*a;}
      }
      actual[k]=10*log10(out/in);
      printf("NATURAL %.0f Hz @ %.0f: %+.2f dB\n",hz[k],rate,actual[k]);
    }
    if(actual[1]<-.5||actual[1]>.5||actual[3]>-2.3||actual[3]<-3.1||actual[0]<-1.2||actual[0]>-.6||actual[4]<-1.3||actual[4]>-.5)return 9;
    setupDSP(&e,rate,5);
    for(int i=0;i<200000;i++){
      seed=1664525u*seed+1013904223u;float l=(float)((double)seed/2147483648.0-1);
      seed=1664525u*seed+1013904223u;float r=(float)((double)seed/2147483648.0-1),a,b;
      render(&e,l,r,&a,&b);
      if(!isfinite(a)||!isfinite(b)||fabs(a)>.980001||fabs(b)>.980001)return 10;
    }
  }
  printf("PASS Natural Warmth frequency and peak audits\n");
  for(int ri=0;ri<2;ri++){
    double rate=ri?44100.:48000.;
    double hz[]={60,260,550,2250,4200,9000};
    for(int kind=0;kind<2;kind++)for(int k=0;k<6;k++){
      setupDSP(&e,rate,6);
      double in=0,out=0,err=0;
      for(int i=0;i<(int)(rate*2);i++){
        float a,b,x=.25*sin(2*M_PI*hz[k]*i/rate);
        render(&e,x,kind?-x:x,&a,&b);
        if(!isfinite(a)||!isfinite(b)||fabs(a)>.980001||fabs(b)>.980001)return 11;
        if(i>=rate){in+=x*x;out+=a*a;err=fmax(err,fabs(kind?a+b:a-b));}
      }
      double db=10*log10(out/in);
      printf("FOCUS %s %.0f Hz @ %.0f: %+.2f dB, symmetry %.2g\n",kind?"SIDE":"MID",hz[k],rate,db,err);
      if(err>1e-6||db>4||db< -4||(k==0&&db>0))return 12;
    }
    // Identical mono output with and without independent side signal,
    // at levels below peak guard. Tests actual fold-down invariant.
    Engine em,es;setupDSP(&em,rate,6);setupDSP(&es,rate,6);
    for(int i=0;i<96000;i++){
      float m=.12*sin(2*M_PI*550*i/rate),side=.11*sin(2*M_PI*4400*i/rate),a,b,c,d;
      render(&em,m,m,&a,&b);render(&es,m+side,m-side,&c,&d);
      if(fabs(.5*(c+d)-.5*(a+b))>2e-6)return 13;
    }
    setupDSP(&e,rate,6);
    for(int i=0;i<400000;i++){
      seed=1664525u*seed+1013904223u;float l=(float)((double)seed/2147483648.0-1);
      seed=1664525u*seed+1013904223u;float r=(float)((double)seed/2147483648.0-1),a,b;
      render(&e,l,r,&a,&b);
      if(!isfinite(a)||!isfinite(b)||fabs(a)>.980001||fabs(b)>.980001)return 14;
    }
  }
  printf("PASS Studio Focus: mono fold-down, symmetry and peak guard\n");
  for(int ri=0;ri<2;ri++){
    double rate=ri?44100.:48000.;
    double hz[]={60,260,550,2000,3700,9000};
    for(int kind=0;kind<2;kind++)for(int k=0;k<6;k++){
      setupDSP(&e,rate,7);double in=0,out=0,err=0;
      for(int i=0;i<(int)(rate*2);i++){
        float a,b,x=.18*sin(2*M_PI*hz[k]*i/rate);
        render(&e,x,kind?-x:x,&a,&b);
        if(!isfinite(a)||!isfinite(b)||fabs(a)>.980001||fabs(b)>.980001)return 15;
        if(i>=rate){in+=x*x;out+=a*a;err=fmax(err,fabs(kind?a+b:a-b));}
      }
      double db=10*log10(out/in);
      printf("SPATIAL %s %.0f Hz: %+.2f dB, symmetry %.2g\n",kind?"SIDE":"MID",hz[k],db,err);
      if(err>1e-6||db>6.8||db< -4||(k==0&&db>.5))return 16;
    }
    setupDSP(&e,rate,7);double hs=0,hc=0,fs=0,fc=0;
    for(int i=0;i<(int)(rate*2);i++){
      float a,b,x=.35*sin(2*M_PI*65*i/rate);
      render(&e,x,x,&a,&b);
      if(i>=rate){hs+=a*sin(2*M_PI*130*i/rate);hc+=a*cos(2*M_PI*130*i/rate);fs+=a*sin(2*M_PI*65*i/rate);fc+=a*cos(2*M_PI*65*i/rate);}
    }
    double harmonic=2*hypot(hs,hc)/rate,fundamental=2*hypot(fs,fc)/rate;
    printf("SPATIAL 65Hz fundamental %.5f 130Hz harmonic %.5f\n",fundamental,harmonic);
    if(harmonic<.004||harmonic>.037||fundamental>.36||fundamental<.20)return 17;
    Engine em,es;setupDSP(&em,rate,7);setupDSP(&es,rate,7);
    for(int i=0;i<96000;i++){
      float m=.10*sin(2*M_PI*65*i/rate),side=.10*sin(2*M_PI*4400*i/rate),a,b,c,d;
      render(&em,m,m,&a,&b);render(&es,m+side,m-side,&c,&d);
      if(fabs(.5*(c+d)-.5*(a+b))>2e-6)return 18;
    }
    setupDSP(&e,rate,7);
    for(int i=0;i<400000;i++){
      seed=1664525u*seed+1013904223u;float l=(float)((double)seed/2147483648.0-1);
      seed=1664525u*seed+1013904223u;float r=(float)((double)seed/2147483648.0-1),a,b;
      render(&e,l,r,&a,&b);
      if(!isfinite(a)||!isfinite(b)||fabs(a)>.980001||fabs(b)>.980001)return 19;
    }
  }
  printf("PASS Spatial Bass: harmonic bound, mono invariant, stereo symmetry, peak safety\n");
  // The new tuner at 100/100/100 must reproduce the liked version 9.
  atomic_store(&bassPct,100);atomic_store(&voicePct,100);atomic_store(&spacePct,100);atomic_store(&detailPct,0);atomic_store(&maskPct,0);atomic_store(&bridgePct,0);
  Engine ref,tun;setupDSP(&ref,44100,7);setupDSP(&tun,44100,8);
  double maxerr=0;
  for(int i=0;i<200000;i++){
    seed=1664525u*seed+1013904223u;float l=(float)((double)seed/2147483648.0-1);
    seed=1664525u*seed+1013904223u;float r=(float)((double)seed/2147483648.0-1),a,b,c,d;
    render(&ref,l,r,&a,&b);render(&tun,l,r,&c,&d);
    maxerr=fmax(maxerr,fmax(fabs(a-c),fabs(b-d)));
  }
  printf("REFERENCE max error %.9g\n",maxerr);if(maxerr>2e-6)return 20;
  for(int ri=0;ri<2;ri++){
    double rate=ri?44100.:48000.;
    for(int i=0;i<3;i++){
      int settings[3]={0,110,125};
      atomic_store(&bassPct,settings[i]);atomic_store(&voicePct,settings[i]);atomic_store(&spacePct,settings[i]);
      setupDSP(&tun,rate,8);
      for(int j=0;j<200000;j++){
        if(j%10000==0){atomic_store(&bassPct,(j%20000)?125:0);atomic_store(&voicePct,(j%20000)?125:0);atomic_store(&spacePct,(j%20000)?125:0);}
        seed=1664525u*seed+1013904223u;float l=(float)((double)seed/2147483648.0-1);
        seed=1664525u*seed+1013904223u;float r=(float)((double)seed/2147483648.0-1),a,b;
        render(&tun,l,r,&a,&b);
        if(!isfinite(a)||!isfinite(b)||fabs(a)>.980001||fabs(b)>.980001)return 21;
      }
    }
  }
  printf("PASS Spatial Tuner reference equivalence and live-adjustment stress\n");
  for(int ri=0;ri<2;ri++){
    double rate=ri?44100.:48000.;
    atomic_store(&bassPct,118);atomic_store(&voicePct,120);atomic_store(&spacePct,122);
    atomic_store(&detailPct,0);Engine off;setupDSP(&off,rate,8);
    atomic_store(&detailPct,100);Engine on;setupDSP(&on,rate,8);
    double early=0,earlyBase=0,late=0,lateBase=0;
    // Direct microdetail unit test after the EQ: all subsequent x are
    // identical, so the measured difference is solely transient processing.
    for(int i=0;i<(int)(rate*.6);i++){
      double x=i<rate*.05?0.:.15*sin(2*M_PI*3200*i/rate);
      double a=microdetail(&off,0,x),b=microdetail(&on,0,x);
      if(!isfinite(b)||fabs(b-a)>.0350001)return 22;
      if(i>=rate*.054&&i<rate*.075){early+=b*b;earlyBase+=a*a;}
      if(i>=rate*.45){late+=b*b;lateBase+=a*a;}
    }
    double edb=10*log10(early/earlyBase),ldb=10*log10(late/lateBase);
    printf("DETAIL %.0f Hz onset %+.3f dB sustained %+.3f dB\n",rate,edb,ldb);
    if(edb<.4||edb>2.6||fabs(ldb)>.15)return 23;
    setupDSP(&on,rate,8);
    for(int i=0;i<400000;i++){
      seed=1664525u*seed+1013904223u;float l=(float)((double)seed/2147483648.0-1);
      seed=1664525u*seed+1013904223u;float r=(float)((double)seed/2147483648.0-1),a,b;
      render(&on,l,r,&a,&b);
      if(!isfinite(a)||!isfinite(b)||fabs(a)>.980001||fabs(b)>.980001)return 24;
    }
  }
  printf("PASS Microdetail bounded onset lift, sustained tone and peak audit\n");
  for(int ri=0;ri<2;ri++){
    double rate=ri?44100.:48000.;
    atomic_store(&maskPct,100);
    for(int mix=0;mix<=1;mix++){
      setupDSP(&e,rate,8);
      double bs=0,bc=0,ps=0,pc=0;
      for(int i=0;i<(int)(rate*3);i++){
        double t=i/rate,body=.30*sin(2*M_PI*320*t),presence=mix*.08*sin(2*M_PI*2500*t);
        double y=adaptiveSeparation(&e,body+presence);
        if(!isfinite(y)||fabs(y)>1.)return 25;
        if(i>=2*rate){bs+=y*sin(2*M_PI*320*t);bc+=y*cos(2*M_PI*320*t);ps+=y*sin(2*M_PI*2500*t);pc+=y*cos(2*M_PI*2500*t);}
      }
      double db=20*log10(2*hypot(bs,bc)/rate/.30);
      double pd=mix?20*log10(2*hypot(ps,pc)/rate/.08):0.;
      printf("SEPARATION %s body %+.3f dB presence %+.3f dB\n",mix?"mixed":"solo",db,pd);
      if((!mix&&fabs(db)>.15)||(mix&&(db>-.5||db<-1.9||fabs(pd)>.25)))return 26;
    }
    atomic_store(&maskPct,100);atomic_store(&detailPct,100);atomic_store(&bridgePct,100);atomic_store(&bassPct,125);atomic_store(&voicePct,125);atomic_store(&spacePct,125);
    setupDSP(&e,rate,8);
    for(int i=0;i<400000;i++){
      seed=1664525u*seed+1013904223u;float l=(float)((double)seed/2147483648.0-1);
      seed=1664525u*seed+1013904223u;float r=(float)((double)seed/2147483648.0-1),a,b;
      render(&e,l,r,&a,&b);
      if(!isfinite(a)||!isfinite(b)||fabs(a)>.980001||fabs(b)>.980001)return 27;
    }
  }
  printf("PASS adaptive separation masking selectivity and combined maximum controls\n");
  return 0;
}
// ---------- self-test for the Studio engine and ear tuning ----------
#define CHECK(ok,...) do{ if(!(ok)){printf("FAIL " __VA_ARGS__);printf("\n");return 40;} }while(0)
static double testTexture;                                // the other checks look at one stage at a time
static double toneOut(double rate,const int *p,double hz,double amp,int side,double at){   // level of `at` when playing `hz`
 static Tune2 t;static _Atomic int vol;static Studio2 e;double s=0,c=0;
 for(int i=0;i<P_N;i++)atomic_store(&t.v[i],p[i]);
 studioInit(&e,rate,&t,&vol);e.texture=testTexture;e.channels=0;
 for(int i=0;i<(int)rate*2;i++){double x=amp*sin(2*M_PI*hz*i/rate),l,r;studioRender(&e,x,side?-x:x,&l,&r);if(i>=rate){s+=l*sin(2*M_PI*at*i/rate);c+=l*cos(2*M_PI*at*i/rate);}}
 return 2*hypot(s,c)/rate;
}
static void classicForTest(void *ctx,double l,double r,double *a,double *b){float x,y;render(ctx,(float)l,(float)r,&x,&y);*a=x;*b=y;}
static int studioSelfTest(void){
 const int flat[P_N]={[P_WARM]=50},most[P_N]={100,100,100,100,100,100,100,100},usual[P_N]={85,50,85,75,40,45,50,50};
 const double hz[]={100,400,1000,3600,9000};
 for(int k=0;k<5;k++)for(int side=0;side<2;side++){double d=20*log10(toneOut(48000,flat,hz[k],.1,side,hz[k])/.1);CHECK(fabs(d)<.1,"neutral %.0f Hz is off by %.2f dB",hz[k],d);}
 int loudBass[P_N]={[P_FULL]=100,[P_WARM]=50};
 double leak=toneOut(44100,loudBass,220,.3,0,440)/toneOut(44100,loudBass,220,.3,0,220);CHECK(leak<.005,"voice leaks into bass: %.4f",leak);
 double made=toneOut(44100,loudBass,45,.3,0,90)/.3;CHECK(made>.15&&made<.8,"bass harmonic %.3f",made);
 printf("PASS studio: neutral is transparent, bass ignores voices (%.2f%%), 45 Hz note gains a 90 Hz harmonic (%.0f%%)\n",100*leak,100*made);
 testTexture=TEXTURE;
 double second=toneOut(44100,flat,440,.2,0,880)/.2,third=toneOut(44100,flat,440,.2,0,1320)/.2,soft=toneOut(44100,flat,440,.002,0,880)/.002;
 CHECK(second>.02&&second<.15&&third<second,"texture harmonics %.3f %.3f",second,third);
 CHECK(fabs(20*log10(soft/second))<1,"texture changes with loudness: %.3f %.3f",soft,second);
 double moved=20*log10(toneOut(44100,flat,440,.2,0,440)/.2);CHECK(fabs(moved)<.5,"texture moves the note itself by %.2f dB",moved);
 printf("PASS studio: texture adds soft 2nd and 3rd harmonics (%.1f%%, %.1f%%), alike for loud and quiet notes\n",100*second,100*third);
 // Speaker fit: fills the measured hole, drops what the speakers can't play, and is off elsewhere.
 {testTexture=0;double off=toneOut(44100,flat,580,.1,0,580),lowOff=toneOut(44100,flat,35,.1,0,35);atomic_store(&speakerFit,1);
  double mid=20*log10(toneOut(44100,flat,580,.1,0,580)/off),low=20*log10(toneOut(44100,flat,35,.1,0,35)/lowOff),top=20*log10(toneOut(44100,flat,3000,.1,0,3000)/.1);atomic_store(&speakerFit,0);testTexture=TEXTURE;
  CHECK(fabs(mid-fitDb)<.1&&low<-2&&fabs(top)<.3,"speaker fit %.2f %.2f %.2f dB",mid,low,top);
  printf("PASS studio: speaker fit adds %.1f dB at 580 Hz, removes %.1f dB at 35 Hz, leaves 3 kHz alone\n",mid,-low);}
 // Band channels: they add back up exactly, and lift soft words more than loud ones.
 {Svf f[3];for(int i=0;i<3;i++){memset(&f[i],0,sizeof f[i]);svfSet(&f[i],K_LP,48000,splitHz[i],.7071,0);}
  unsigned seed=5;for(int i=0;i<48000;i++){seed=1664525u*seed+1013904223u;double x=seed/2147483648.-1,b[CH];split4(f,x,b);CHECK(fabs(b[0]+b[1]+b[2]+b[3]-x)<1e-12,"channels do not add back up");}
  static Studio2 e;static Tune2 t;static _Atomic int v;double gap[2];for(int i=0;i<P_N;i++)atomic_store(&t.v[i],flat[i]);
  for(int on=0;on<2;on++){double p[2]={0};studioInit(&e,48000,&t,&v);if(!on)e.channels=0;
   for(int i=0;i<48000*14;i++){int soft=(i/24000)&1,at=i%24000;double x=(soft?.03:.3)*sin(2*M_PI*600*i/48000.),l,r;studioRender(&e,x,x,&l,&r);CHECK(l==r,"channels moved the center");if(i>48000*10&&at>12000)p[soft]+=l*l;}
   gap[on]=db2(p[0])-db2(p[1]);}
  double lift=gap[0]-gap[1];CHECK(lift>1.5&&lift<4.5,"soft words lifted by %.1f dB",lift);
  printf("PASS studio: band channels add back up exactly and bring soft words up %.1f dB\n",lift);}
 static Bus2 q;static Tune2 a,b;static _Atomic int vol;static Engine old;
 for(int ri=0;ri<3;ri++){
  double rate=(double[]){44100,48000,96000}[ri];unsigned seed=7;
  for(int i=0;i<P_N;i++){atomic_store(&a.v[i],most[i]);atomic_store(&b.v[i],usual[i]);}
  atomic_store(&vol,-400);setupDSP(&old,rate,8);atomic_store(&q.active,SLOT_A);busInit(&q,rate,&a,&b,&vol,classicForTest,&old);atomic_store(&q.armed,15);
  for(int i=0;i<(int)rate*4;i++){
   seed=1664525u*seed+1013904223u;double l=seed/2147483648.-1;seed=1664525u*seed+1013904223u;double r=seed/2147483648.-1,x,y;
   if(i%5000==0)atomic_store(&q.active,(i/5000)%SLOTS);
   if(i==9999)l=NAN;
   if(i==19999)r=INFINITY;
   busRender(&q,l,r,&x,&y);CHECK(isfinite(x)&&isfinite(y)&&fabs(x)<=.9701&&fabs(y)<=.9701,"peak %.4f %.4f at %.0f Hz",x,y,rate);
  }
 }
 printf("PASS studio: stays under the ceiling with full-scale noise, every slot, bad samples, 44.1 to 96 kHz\n");
 // The same mix through each slot must land within half a dB, and stay centered when mono.
 double level[SLOTS];
 for(int s=0;s<SLOTS;s++){
  for(int i=0;i<P_N;i++){atomic_store(&a.v[i],usual[i]);atomic_store(&b.v[i],most[i]);}
  atomic_store(&vol,0);setupDSP(&old,44100,8);atomic_store(&q.active,s);atomic_store(&q.matched,1);busInit(&q,44100,&a,&b,&vol,classicForTest,&old);atomic_store(&q.armed,15);
  Svf k[2];kInit(k,44100);double sum=0;
  for(int i=0;i<44100*8;i++){double t=i/44100.,x=.12*sin(2*M_PI*90*t)+.1*sin(2*M_PI*440*t)+.06*sin(2*M_PI*1500*t)+.03*sin(2*M_PI*5000*t),l,r;
   busRender(&q,x,x,&l,&r);CHECK(l==r,"mono drifted off center in slot %d",s);double y=svf(&k[1],svf(&k[0],l));if(i>44100*6)sum+=y*y;}
  level[s]=db2(sum/88200);CHECK(fabs(level[s]-level[0])<.5,"slot %d is %.2f dB off the original",s,level[s]-level[0]);
 }
 printf("PASS studio: loudness match vs original: classic %+.2f, A %+.2f, B %+.2f dB\n",level[1]-level[0],level[2]-level[0],level[3]-level[0]);
 // In normal listening Original passes at its true level and Studio uses the free room.
 atomic_store(&q.matched,0);double sum[2]={0};
 for(int s=0;s<2;s++){
  for(int i=0;i<P_N;i++)atomic_store(&a.v[i],usual[i]);
  setupDSP(&old,44100,8);atomic_store(&q.active,s?SLOT_A:SLOT_ORIGINAL);busInit(&q,44100,&a,&b,&vol,classicForTest,&old);Svf k[2];kInit(k,44100);
  for(int i=0;i<44100*20;i++){double t=i/44100.,x=.06*sin(2*M_PI*90*t)+.05*sin(2*M_PI*440*t)+.03*sin(2*M_PI*1500*t),l,r;busRender(&q,x,x,&l,&r);double y=svf(&k[1],svf(&k[0],l));if(i>44100*16)sum[s]+=y*y;}
 }
 double lift=db2(sum[1])-db2(sum[0]);CHECK(lift>4&&lift<7,"normal listening level is %+.2f dB",lift);
 printf("PASS studio: normal listening plays quiet music %+.1f dB above the original\n",lift);
 // Simulated listeners. One has a secret favourite and answers honestly, one never
 // hears a difference, one guesses.
 const int secret[P_N]={50,25,60,40,40,70,50,50};int start[P_N];memcpy(start,usual,sizeof start);
 for(int who=0;who<3;who++)for(unsigned run=1;run<=50;run++){
  EarTuner t;unsigned r=run*7919;earBegin(&t,start,r);int guard=0;
  while(t.stage==EAR_TUNE&&guard++<60){
   double ca=0,ba=0;for(int i=0;i<P_N;i++){ca+=pow(t.cand[i]-secret[i],2);ba+=pow(t.best[i]-secret[i],2);CHECK(t.cand[i]>=0&&t.cand[i]<=100,"control out of range");}
   r=r*1664525u+1013904223u;int likesCand=ca<ba;
   earVote(&t,who==0?(likesCand==t.candFirst?1:2):who==1?EAR_SAME:(int)((r>>10)%3),(r>>16)&1);
  }
  CHECK(t.stage==EAR_PROOF,"ear tuning did not finish");
  if(who==0)for(int i=0;i<P_N;i++)CHECK(abs(t.best[i]-secret[i])<=18,"%s ended at %d, favourite %d",(const char*[]){"bass","warmth","voice","width","smooth","air","-","-"}[i],t.best[i],secret[i]);
  if(who==1)CHECK(!memcmp(t.best,start,sizeof start),"changed the sound without a preference");
  for(int i=0;i<EAR_PROOFS;i++)earVote(&t,t.candFirst?1:2,i);
  CHECK(t.stage==EAR_DONE&&t.hits[0]==3&&t.hits[1]==3,"blind check miscounted");
  if(who==0&&run==1)printf("PASS ear tuning: found a hidden preference in %d rounds\n",t.round-1);
 }
 return 0;
}
static OSStatus prop(AudioObjectID id,AudioObjectPropertySelector sel,AudioObjectPropertyScope scope,void *data,UInt32 n){
  AudioObjectPropertyAddress a={sel,scope,kAudioObjectPropertyElementMain};
  return AudioObjectGetPropertyData(id,&a,0,NULL,&n,data);
}
static AudioObjectID defaultOutput(void) {
 AudioObjectID d=0; prop(kAudioObjectSystemObject,kAudioHardwarePropertyDefaultOutputDevice,kAudioObjectPropertyScopeGlobal,&d,sizeof(d)); return d;
}
static BOOL isBuiltInSpeaker(AudioObjectID d){
 if(!d)return NO;
 UInt32 transport=0;CFStringRef name=NULL;
 if(prop(d,kAudioDevicePropertyTransportType,kAudioObjectPropertyScopeGlobal,&transport,sizeof(transport))||transport!=kAudioDeviceTransportTypeBuiltIn)return NO;
 if(prop(d,kAudioObjectPropertyName,kAudioObjectPropertyScopeGlobal,&name,sizeof(name))||!name)return NO;
 NSString *n=CFBridgingRelease(name);return [n.lowercaseString containsString:@"speaker"];
}
static BOOL stereoFloat(AudioStreamBasicDescription f){
 return f.mFormatID==kAudioFormatLinearPCM&&(f.mFormatFlags&kAudioFormatFlagIsFloat)&&f.mBitsPerChannel==32&&f.mChannelsPerFrame==2&&f.mSampleRate>=32000&&f.mSampleRate<=96000;
}
typedef struct {float *l,*r; UInt32 n, stride;} Channels;
static BOOL channels(const AudioBufferList *b,Channels *v){
 if(!b)return NO;
 if(b->mNumberBuffers==1&&b->mBuffers[0].mNumberChannels==2&&b->mBuffers[0].mData&&b->mBuffers[0].mDataByteSize%8==0){
  v->l=b->mBuffers[0].mData;v->r=v->l+1;v->n=b->mBuffers[0].mDataByteSize/8;v->stride=2;return YES;
 }
 if(b->mNumberBuffers==2&&b->mBuffers[0].mNumberChannels==1&&b->mBuffers[1].mNumberChannels==1&&b->mBuffers[0].mData&&b->mBuffers[1].mData&&b->mBuffers[0].mDataByteSize==b->mBuffers[1].mDataByteSize&&b->mBuffers[0].mDataByteSize%4==0){
  v->l=b->mBuffers[0].mData;v->r=b->mBuffers[1].mData;v->n=b->mBuffers[0].mDataByteSize/4;v->stride=1;return YES;
 }
 return NO;
}
// ---------- live audio ----------
static Bus2 bus;
static Tune2 tuneA,tuneB;                                // your sound, and the hidden copy used by ear tuning
static _Atomic int volumeTenths;
static void classicSound(void *ctx,double l,double r,double *ol,double *orr){float a,b;render(ctx,(float)l,(float)r,&a,&b);*ol=a;*orr=b;}
static OSStatus io(AudioObjectID dev,const AudioTimeStamp *now,const AudioBufferList *input,const AudioTimeStamp *it,AudioBufferList *output,const AudioTimeStamp *ot,void *ctx){
 Engine *e=ctx;
 uint64_t t0=mach_absolute_time();
 atomic_fetch_add(&e->callbacks,1);
 Channels a,b;
 if(!channels(input,&a)||!channels(output,&b)||a.n!=b.n){
  if(output)for(UInt32 j=0;j<output->mNumberBuffers;j++)if(output->mBuffers[j].mData)memset(output->mBuffers[j].mData,0,output->mBuffers[j].mDataByteSize);
  atomic_store(&e->fault,1);return noErr;
 }
 BOOL audible=NO;
 if(it&&ot&&(it->mFlags&ot->mFlags&kAudioTimeStampHostTimeValid)&&ot->mHostTime>it->mHostTime)
  atomic_store_explicit(&routeTenths,(int)lround((ot->mHostTime-it->mHostTime)*clockNanos/1e5),memory_order_relaxed);
 if(it&&(it->mFlags&kAudioTimeStampSampleTimeValid)){
   if(sampleKnown&&fabs(it->mSampleTime-expectedSample)>1.)atomic_fetch_add_explicit(&sampleGaps,1,memory_order_relaxed);
   expectedSample=it->mSampleTime+a.n; sampleKnown=YES;
 }
 for(UInt32 i=0;i<a.n;i++){
  float l=a.l[i*a.stride],r=a.r[i*a.stride];double x,y;
  if(fabsf(l)>1e-5f||fabsf(r)>1e-5f)audible=YES;
  busRender(&bus,l,r,&x,&y);
  b.l[i*b.stride]=(float)x;b.r[i*b.stride]=(float)y;
 }
 if(audible)atomic_store(&e->signal,1);
 atomic_fetch_add(&e->frames,a.n);
 if(a.n>0){
   double elapsed=(mach_absolute_time()-t0)*clockNanos;
   unsigned int load=(unsigned int)fmin(1000000,1000*elapsed/(1e9*a.n/e->rate));
   unsigned int prev=atomic_load_explicit(&maxBudgetPermille,memory_order_relaxed);
   if(load>prev)atomic_store_explicit(&maxBudgetPermille,load,memory_order_relaxed);
   if(load>=1000)atomic_fetch_add_explicit(&deadlineMiss,1,memory_order_relaxed);
 }
 return noErr;
}
static void readVolume(AudioObjectID d){
 Float32 db=0;
 if(prop(d,kAudioDevicePropertyVolumeDecibels,kAudioObjectPropertyScopeOutput,&db,sizeof(db))==noErr&&isfinite(db))
  atomic_store(&volumeTenths,(int)lround(10*fmax(-60,fmin(0,db))));
}
// Is any other app sending sound to an output right now?
static BOOL othersPlaying(void){
 AudioObjectPropertyAddress a={kAudioHardwarePropertyProcessObjectList,kAudioObjectPropertyScopeGlobal,kAudioObjectPropertyElementMain};
 UInt32 n=0;if(AudioObjectGetPropertyDataSize(kAudioObjectSystemObject,&a,0,NULL,&n)||!n)return NO;
 NSMutableData *ids=[NSMutableData dataWithLength:n];
 if(AudioObjectGetPropertyData(kAudioObjectSystemObject,&a,0,NULL,&n,ids.mutableBytes))return NO;
 const AudioObjectID *p=ids.bytes;
 for(UInt32 i=0;i<n/sizeof(*p);i++){
  pid_t pid=0;UInt32 on=0;
  prop(p[i],kAudioProcessPropertyPID,kAudioObjectPropertyScopeGlobal,&pid,sizeof(pid));
  prop(p[i],kAudioProcessPropertyIsRunningOutput,kAudioObjectPropertyScopeGlobal,&on,sizeof(on));
  if(on&&pid!=getpid())return YES;
 }
 return NO;
}
static void stopAudio(void){
 if(aggregate&&proc&&started)AudioDeviceStop(aggregate,proc);
 started=NO;
 if(aggregate&&proc)AudioDeviceDestroyIOProcID(aggregate,proc);
 proc=NULL;
 if(aggregate&&overloadListener)AudioObjectRemovePropertyListener(aggregate,&overloadAddr,overListener,NULL);overloadListener=NO;
 if(aggregate)AudioHardwareDestroyAggregateDevice(aggregate);aggregate=0;
 if(tap)AudioHardwareDestroyProcessTap(tap);tap=0;speaker=0;
}
static NSString *startAudio(void){
 if(started)return nil;
 speaker=defaultOutput();
 if(!speaker)return @"No default output device.";
 if(!isBuiltInSpeaker(speaker)){stopAudio();return @"Select your MacBook's built-in speakers first.";}
 CFStringRef uid=NULL;
 OSStatus err=prop(speaker,kAudioDevicePropertyDeviceUID,kAudioObjectPropertyScopeGlobal,&uid,sizeof(uid));
 if(err||!uid){stopAudio();return @"Could not read speaker device.";}
 NSString *uidString=CFBridgingRelease(uid);
 AudioStreamBasicDescription outFmt={0};
 err=prop(speaker,kAudioDevicePropertyStreamFormat,kAudioObjectPropertyScopeOutput,&outFmt,sizeof(outFmt));
 if(err||!stereoFloat(outFmt)){stopAudio();return @"Unsupported speaker format; unchanged.";}
 // Make a device-specific, two-channel tap, excluding our playback process.
 AudioObjectPropertyAddress tr={kAudioHardwarePropertyTranslatePIDToProcessObject,kAudioObjectPropertyScopeGlobal,kAudioObjectPropertyElementMain};
 pid_t pid=getpid(); AudioObjectID own=0; UInt32 size=sizeof(own);
 err=AudioObjectGetPropertyData(kAudioObjectSystemObject,&tr,sizeof(pid),&pid,&size,&own);
 if(err||!own){stopAudio();return @"Could not identify this app in Core Audio; no tap started.";}
 CATapDescription *desc=[[CATapDescription alloc] initExcludingProcesses:@[@(own)] andDeviceUID:uidString withStream:0];
 desc.name=@"Smooth Studio";
 desc.UUID=[NSUUID UUID];desc.privateTap=YES;desc.muteBehavior=CATapMutedWhenTapped;
 err=AudioHardwareCreateProcessTap(desc,&tap);
 if(err||!tap){stopAudio();return [NSString stringWithFormat:@"Audio tap failed (%d). Check System Audio Recording permission.",(int)err];}
 AudioStreamBasicDescription inFmt={0};
 err=prop(tap,kAudioTapPropertyFormat,kAudioObjectPropertyScopeGlobal,&inFmt,sizeof(inFmt));
 if(err||!stereoFloat(inFmt)||fabs(inFmt.mSampleRate-outFmt.mSampleRate)>.1){NSString *detail=[NSString stringWithFormat:@"Format mismatch: tap %.0f Hz/%u ch; speakers %.0f Hz/%u ch (err %d). Direct sound kept.",inFmt.mSampleRate,inFmt.mChannelsPerFrame,outFmt.mSampleRate,outFmt.mChannelsPerFrame,(int)err];stopAudio();return detail;}
 readVolume(speaker);
 setupDSP(&tuner,inFmt.mSampleRate,8);
 busInit(&bus,inFmt.mSampleRate,&tuneA,&tuneB,&volumeTenths,classicSound,&tuner);
 NSDictionary *info=@{
  @kAudioAggregateDeviceNameKey:@"Smooth Studio private DSP",
  @kAudioAggregateDeviceUIDKey:[NSUUID UUID].UUIDString,
  @kAudioAggregateDeviceIsPrivateKey:@YES,
  @kAudioAggregateDeviceMainSubDeviceKey:uidString,
  @kAudioAggregateDeviceSubDeviceListKey:@[@{@kAudioSubDeviceUIDKey:uidString}],
  @kAudioAggregateDeviceTapListKey:@[@{@kAudioSubTapUIDKey:desc.UUID.UUIDString,@kAudioSubTapDriftCompensationKey:@YES}],
  @kAudioAggregateDeviceTapAutoStartKey:@NO,
  @kAudioAggregateDeviceIsStackedKey:@NO
 };
 err=AudioHardwareCreateAggregateDevice((__bridge CFDictionaryRef)info,&aggregate);
 if(err||!aggregate){stopAudio();return [NSString stringWithFormat:@"Private audio route failed (%d).",(int)err];}
 mach_timebase_info_data_t tb;mach_timebase_info(&tb);clockNanos=(double)tb.numer/tb.denom;
 sampleKnown=NO;atomic_store(&maxBudgetPermille,0);atomic_store(&deadlineMiss,0);atomic_store(&sampleGaps,0);atomic_store(&deviceOverloads,0);
 overloadListener=AudioObjectAddPropertyListener(aggregate,&overloadAddr,overListener,NULL)==noErr;
 setChunk(CHUNK_MIN);
 err=AudioDeviceCreateIOProcID(aggregate,io,&tuner,&proc);
 if(err||!proc){stopAudio();return [NSString stringWithFormat:@"Audio callback failed (%d).",(int)err];}
 err=AudioDeviceStart(aggregate,proc);
 if(err){stopAudio();return [NSString stringWithFormat:@"Could not start audio (%d). Check permission.",(int)err];}
 started=YES;
 return nil;
}

// ---------- interface ----------
typedef struct {const char *name,*key,*tip;int start;} Knob;
static const Knob knobs[P_N]={
 [P_FULL]  ={"Fullness","studioFull","More bass and body, and quiet details and note tails stay audible.",85},
 [P_WARM]  ={"Warmth","studioWarmth","50 is neutral. Lower is brighter, higher is warmer.",50},
 [P_VOICE] ={"Voice","studioVoice","Brings singers and lead instruments forward.",85},
 [P_WIDTH] ={"Width","studioWidth","Cancels sound leaking to the opposite ear so music spreads past the laptop.",75},
 [P_SMOOTH]={"Smoothness","studioSmooth","Softens harsh moments only when they happen.",40},
 [P_AIR]   ={"Air","studioAir","Opens up cymbals, breath and room sound.",45},
 [P_ADAPT] ={"Song balance","studioAdapt","Gently evens out dull, boomy or thin recordings as each song plays.",50},
 [P_NIGHT] ={"Low-volume fullness","studioNight","Restores the bass your ears lose when the volume is down. Follows the volume keys.",50},
};
static NSColor *studioColor(CGFloat r,CGFloat g,CGFloat b){return [NSColor colorWithSRGBRed:r green:g blue:b alpha:1];}
#define MINT studioColor(.59,.90,.80)
#define LILAC studioColor(.68,.60,.95)
#define SOFT studioColor(.66,.68,.78)
#define BRIGHT studioColor(.92,.93,.99)
@interface StudioSliderCell : NSSliderCell
@end
@implementation StudioSliderCell
- (void)drawBarInside:(NSRect)r flipped:(BOOL)flipped{
 CGFloat h=5.5, y=NSMidY(r)-h/2;
 NSRect track=NSMakeRect(NSMinX(r)+2,y,MAX(1,NSWidth(r)-4),h);
 [studioColor(.24,.24,.34)setFill];[[NSBezierPath bezierPathWithRoundedRect:track xRadius:h/2 yRadius:h/2]fill];
 CGFloat f=MAX(0,MIN(1,(self.doubleValue-self.minValue)/MAX(.001,self.maxValue-self.minValue)));
 if(f>.001){
   NSRect active=track;active.size.width=MAX(h,track.size.width*f);
   NSBezierPath *p=[NSBezierPath bezierPathWithRoundedRect:active xRadius:h/2 yRadius:h/2];
   NSGradient *gr=[[NSGradient alloc]initWithStartingColor:studioColor(.55,.46,.86) endingColor:studioColor(.59,.90,.80)];
   [gr drawInBezierPath:p angle:0];
 }
}
- (void)drawKnob:(NSRect)r{
 CGFloat d=MIN(17,MIN(NSWidth(r),NSHeight(r)));
 NSRect o=NSMakeRect(NSMidX(r)-d/2,NSMidY(r)-d/2,d,d);
 NSBezierPath *p=[NSBezierPath bezierPathWithOvalInRect:o];[studioColor(.88,.90,1)setFill];[p fill];
 [studioColor(.60,.55,.85)setStroke];p.lineWidth=1.1;[p stroke];
}
@end
static NSSlider *studioSlider(double value,double min,double max,id target,SEL action){
 NSSlider *v=[[NSSlider alloc]initWithFrame:NSZeroRect];v.cell=[StudioSliderCell new];v.minValue=min;v.maxValue=max;v.doubleValue=value;v.continuous=YES;v.target=target;v.action=action;return v;
}
@interface StudioToggle:NSButton
@end
@implementation StudioToggle
- (void)drawRect:(NSRect)dirtyRect{
 NSRect b=self.bounds;BOOL on=self.state==NSControlStateValueOn;
 CGFloat y=NSMidY(b)-10;
 NSRect track=NSMakeRect(2,y,36,20);
 NSBezierPath *p=[NSBezierPath bezierPathWithRoundedRect:track xRadius:10 yRadius:10];
 [(on?studioColor(.36,.68,.60):studioColor(.25,.25,.34))setFill];[p fill];
 [studioColor(.62,.66,.78)setStroke];p.lineWidth=.65;[p stroke];
 NSRect k=NSMakeRect(on?21:5,y+3,14,14);[studioColor(.92,.95,1)setFill];[[NSBezierPath bezierPathWithOvalInRect:k]fill];
 NSDictionary *a=@{NSFontAttributeName:[NSFont systemFontOfSize:13 weight:NSFontWeightMedium],NSForegroundColorAttributeName:studioColor(.86,.87,.95)};
 NSSize ts=[self.title sizeWithAttributes:a];
 [self.title drawAtPoint:NSMakePoint(45,NSMidY(b)-ts.height/2) withAttributes:a];
}
- (void)setState:(NSControlStateValue)state{[super setState:state];[self setNeedsDisplay:YES];}
- (void)mouseDown:(NSEvent*)ev{[super mouseDown:ev];[self setNeedsDisplay:YES];}
@end
static NSButton *studioToggle(NSString *title,id target,SEL action){
 StudioToggle *b=[[StudioToggle alloc]initWithFrame:NSZeroRect];b.title=title;
 [b setButtonType:NSButtonTypeSwitch];b.bordered=NO;b.target=target;b.action=action;
 [b setAccessibilityLabel:title];return b;
}
// A large button that stays lit while it is the one you are hearing.
@interface StudioPill:NSButton
@property(nonatomic) BOOL lit;                          // NSButton flips `state` itself on every click
@end
@implementation StudioPill
- (void)drawRect:(NSRect)dirty{
 BOOL on=self.lit;NSRect r=NSInsetRect(self.bounds,1,1);
 NSBezierPath *p=[NSBezierPath bezierPathWithRoundedRect:r xRadius:10 yRadius:10];
 [(on?studioColor(.30,.26,.50):studioColor(self.isHighlighted?.22:.155,self.isHighlighted?.22:.16,self.isHighlighted?.31:.225))setFill];[p fill];
 [(on?LILAC:studioColor(.29,.29,.40))setStroke];p.lineWidth=on?1.6:1;[p stroke];
 NSDictionary *a=@{NSFontAttributeName:[NSFont systemFontOfSize:14 weight:on?NSFontWeightSemibold:NSFontWeightMedium],NSForegroundColorAttributeName:self.enabled?BRIGHT:studioColor(.45,.46,.55)};
 NSSize s=[self.title sizeWithAttributes:a];[self.title drawAtPoint:NSMakePoint(NSMidX(r)-s.width/2,NSMidY(r)-s.height/2) withAttributes:a];
 if(self.window.firstResponder==self){[LILAC setStroke];NSBezierPath *f=[NSBezierPath bezierPathWithRoundedRect:NSInsetRect(r,3,3) xRadius:7 yRadius:7];f.lineWidth=1;[f stroke];}
}
- (void)setLit:(BOOL)lit{_lit=lit;[self setAccessibilitySelected:lit];self.needsDisplay=YES;}
@end
// What the engine is doing to the center and the sides at this moment.
@interface StudioCurve:NSView
@property BOOL live;
@end
@implementation StudioCurve
static double curveDb(int side,double hz){
 double total=0;
 for(int i=0;i<T_BANDS+2;i++){
  double f=i<T_BANDS?toneHz[i]:harshHz[i-T_BANDS],q=i<T_BANDS?.7:1.3,d=i<T_BANDS?bus.a.curveDb[side][i]:bus.a.calmDb[i-T_BANDS];
  double A=pow(10,d/40),w=hz/f,re=1-w*w,n,m;
  if(i==T_LOW){double k=sqrt(A)*w/q;n=A*A*(pow(A-w*w,2)+k*k);m=pow(1-A*w*w,2)+k*k;}
  else if(i==T_HIGH){double k=sqrt(A)*w/q;n=A*A*(pow(1-A*w*w,2)+k*k);m=pow(A-w*w,2)+k*k;}
  else{n=re*re+pow(w*A/q,2);m=re*re+pow(w/(q*A),2);}
  total+=10*log10(n/m);
 }
 return total;
}
- (void)drawRect:(NSRect)dirty{
 NSRect r=self.bounds;CGFloat w=NSWidth(r),h=NSHeight(r)-14;
 NSDictionary *small=@{NSFontAttributeName:[NSFont systemFontOfSize:10],NSForegroundColorAttributeName:SOFT};
 const double marks[]={50,100,200,500,1000,2000,5000,10000};
 for(int i=0;i<8;i++){
  CGFloat x=w*log(marks[i]/30)/log(18000./30);
  [studioColor(.21,.215,.30)setStroke];[NSBezierPath strokeLineFromPoint:NSMakePoint(x,14) toPoint:NSMakePoint(x,14+h)];
  NSString *t=marks[i]<1000?[NSString stringWithFormat:@"%.0f",marks[i]]:[NSString stringWithFormat:@"%.0fk",marks[i]/1000];
  [t drawAtPoint:NSMakePoint(x-[t sizeWithAttributes:small].width/2,0) withAttributes:small];
 }
 [studioColor(.30,.31,.42)setStroke];[NSBezierPath strokeLineFromPoint:NSMakePoint(0,14+h/2) toPoint:NSMakePoint(w,14+h/2)];
 for(int side=1;side>=0;side--){
  NSBezierPath *p=[NSBezierPath bezierPath];p.lineWidth=side?1.5:2.2;p.lineJoinStyle=NSLineJoinStyleRound;
  for(int x=0;x<=(int)w;x+=3){
   double y=self.live?curveDb(side,30*pow(18000./30,x/w)):0;
   NSPoint q=NSMakePoint(x,14+h/2+fmax(-13,fmin(13,y))/13*h/2);
   if(x)[p lineToPoint:q];else [p moveToPoint:q];
  }
  [(side?LILAC:MINT)setStroke];[p stroke];
 }
 [@"center" drawAtPoint:NSMakePoint(w-78,17) withAttributes:@{NSFontAttributeName:[NSFont systemFontOfSize:11 weight:NSFontWeightMedium],NSForegroundColorAttributeName:MINT}];
 [@"sides" drawAtPoint:NSMakePoint(w-34,17) withAttributes:@{NSFontAttributeName:[NSFont systemFontOfSize:11 weight:NSFontWeightMedium],NSForegroundColorAttributeName:LILAC}];
}
@end
@interface StudioPage:NSView
@end
@implementation StudioPage
- (BOOL)isFlipped{return YES;}
@end
static NSTextField *studioText(NSString *s,CGFloat size,NSFontWeight weight,NSColor *color,NSRect frame,NSView *to){
 NSTextField *t=[NSTextField wrappingLabelWithString:s];t.selectable=NO;t.font=[NSFont systemFontOfSize:size weight:weight];t.textColor=color;t.frame=frame;[to addSubview:t];return t;
}
static NSView *studioCard(NSRect frame,NSView *to){
 NSView *c=[[StudioPage alloc]initWithFrame:frame];c.wantsLayer=YES;c.layer.backgroundColor=studioColor(.105,.11,.16).CGColor;
 c.layer.cornerRadius=16;c.layer.borderWidth=1;c.layer.borderColor=studioColor(.22,.22,.32).CGColor;[to addSubview:c];return c;
}

@interface App : NSObject <NSApplicationDelegate>
@property NSWindow *window;
@property int settle;
@property double recentFaults;
@property NSTextField *status,*health,*earTitle,*earText,*loginStatus;
@property NSButton *autoSwitch,*loginSwitch;
@property StudioPill *power,*cycle,*reset,*undo;
@property NSArray<StudioPill*> *listen,*earButtons;
@property NSView *compareCard,*soundCard,*earCard;
@property StudioCurve *curve;
@property NSArray<NSSlider*> *sliders;
@property NSArray<NSTextField*> *readouts;
@property unsigned long lastFrames;
@property int stalled,stableTicks,loginRefreshTicks,cycleTicks,silentTicks;
@property BOOL autoEnabled,pending,sleeping;
@property AudioObjectID lastAutoOutput;
@property unsigned int prevGaps,prevMisses,prevOverloads;
@end
@implementation App{ EarTuner ear; int heard; int beforeTuning[P_N]; BOOL canUndo; }
- (StudioPill*)pill:(NSString*)title action:(SEL)action tag:(int)tag key:(NSString*)key frame:(NSRect)f to:(NSView*)v{
 StudioPill *b=[[StudioPill alloc]initWithFrame:f];b.title=title;b.bordered=NO;[b setButtonType:NSButtonTypeMomentaryPushIn];
 b.target=self;b.action=action;b.tag=tag;b.keyEquivalent=key;b.keyEquivalentModifierMask=0;[b setAccessibilityLabel:title];[v addSubview:b];return b;
}
- (void)applicationDidFinishLaunching:(NSNotification*)n {
 char model[64]="";size_t size=sizeof model;sysctlbyname("hw.model",model,&size,NULL,0);
 atomic_store(&speakerFit,!strcmp(model,"Mac17,8"));
 const CGFloat W=660,H=786;
 self.window=[[NSWindow alloc]initWithContentRect:NSMakeRect(0,0,W,H) styleMask:NSWindowStyleMaskTitled|NSWindowStyleMaskClosable|NSWindowStyleMaskMiniaturizable backing:NSBackingStoreBuffered defer:NO];
 self.window.releasedWhenClosed=NO;self.window.title=@"Smooth Studio";
 self.window.appearance=[NSAppearance appearanceNamed:NSAppearanceNameDarkAqua];
 self.window.backgroundColor=studioColor(.055,.056,.09);
 StudioPage *v=[[StudioPage alloc]initWithFrame:NSMakeRect(0,0,W,H)];self.window.contentView=v;[self.window center];

 NSImageView *mark=[[NSImageView alloc]initWithFrame:NSMakeRect(24,16,60,60)];
 mark.image=[[NSImage alloc]initWithContentsOfFile:[[NSBundle mainBundle]pathForResource:@"AudioLab" ofType:@"icns"]];
 mark.imageScaling=NSImageScaleProportionallyUpOrDown;[v addSubview:mark];
 studioText(@"Smooth Studio",25,NSFontWeightSemibold,studioColor(.84,.81,1),NSMakeRect(96,14,360,32),v);
 self.status=studioText(@"Off. Your Mac sounds the way Apple tuned it.",13,NSFontWeightMedium,MINT,NSMakeRect(97,46,400,34),v);
 self.power=[self pill:@"Start" action:@selector(toggle:) tag:0 key:@"" frame:NSMakeRect(W-24-130,24,130,40) to:v];

 self.compareCard=studioCard(NSMakeRect(20,92,W-40,104),v);
 NSArray *names=@[@"Original",@"Classic",@"Studio"],*tips=@[@"Untouched music",@"The previous Smooth Studio sound, with your saved settings",@"The new engine, with the settings below"];
 NSMutableArray *pills=[NSMutableArray array];
 for(int i=0;i<3;i++){
  StudioPill *b=[self pill:names[i] action:@selector(listen:) tag:i key:[NSString stringWithFormat:@"%d",i+1] frame:NSMakeRect(16+i*156,16,148,44) to:self.compareCard];
  b.toolTip=tips[i];[pills addObject:b];
 }
 self.listen=pills;
 self.cycle=[self pill:@"Auto-switch" action:@selector(toggleCycle:) tag:0 key:@"" frame:NSMakeRect(16+3*156,16,120,44) to:self.compareCard];
 self.cycle.toolTip=@"Switches between the three every four seconds so you can just listen.";
 studioText(@"Press 1, 2 or 3 while music plays. Auto-switch also evens out their loudness.",12,NSFontWeightRegular,SOFT,NSMakeRect(16,70,W-72,20),self.compareCard);

 self.soundCard=studioCard(NSMakeRect(20,208,W-40,378),v);
 self.curve=[[StudioCurve alloc]initWithFrame:NSMakeRect(16,14,W-72,92)];[self.curve setAccessibilityLabel:@"Live tone curve"];[self.soundCard addSubview:self.curve];
 NSMutableArray *sl=[NSMutableArray array],*rd=[NSMutableArray array];
 for(int i=0;i<P_N;i++){
  CGFloat x=16+(i%2)*302,y=122+(i/2)*52,w=286;NSString *name=@(knobs[i].name);
  studioText(name,14,NSFontWeightSemibold,BRIGHT,NSMakeRect(x,y,w-50,19),self.soundCard);
  NSTextField *num=studioText(@"",13,NSFontWeightMedium,studioColor(.71,.87,1),NSMakeRect(x+w-46,y,46,19),self.soundCard);num.alignment=NSTextAlignmentRight;num.font=[NSFont monospacedDigitSystemFontOfSize:13 weight:NSFontWeightMedium];
  NSSlider *s=studioSlider(knobs[i].start,0,100,self,@selector(knobs:));s.frame=NSMakeRect(x-2,y+20,w+4,24);s.toolTip=@(knobs[i].tip);[s setAccessibilityLabel:name];[self.soundCard addSubview:s];
  [sl addObject:s];[rd addObject:num];
 }
 self.sliders=sl;self.readouts=rd;
 self.reset=[self pill:@"Reset sound" action:@selector(resetTune:) tag:0 key:@"" frame:NSMakeRect(16,334,140,32) to:self.soundCard];
 self.undo=[self pill:@"Undo ear tuning" action:@selector(undoTuning:) tag:0 key:@"" frame:NSMakeRect(164,334,160,32) to:self.soundCard];self.undo.enabled=NO;

 self.earCard=studioCard(NSMakeRect(20,598,W-40,116),v);
 self.earTitle=studioText(@"",15,NSFontWeightSemibold,BRIGHT,NSMakeRect(16,12,W-72,21),self.earCard);
 self.earText=studioText(@"",12,NSFontWeightRegular,SOFT,NSMakeRect(16,34,W-72,34),self.earCard);
 NSMutableArray *eb=[NSMutableArray array];
 NSArray *et=@[@"Hear 1",@"Hear 2",@"1 is better",@"Can't tell",@"2 is better",@"Finish"];
 const CGFloat ex[]={16,102,206,312,418,524},ew[]={78,78,98,98,98,80};
 for(int i=0;i<6;i++)[eb addObject:[self pill:et[i] action:@selector(earButton:) tag:i key:@"" frame:NSMakeRect(ex[i],72,ew[i],34) to:self.earCard]];
 [eb addObject:[self pill:@"Find my golden ratio" action:@selector(earButton:) tag:6 key:@"" frame:NSMakeRect(16,72,180,34) to:self.earCard]];
 self.earButtons=eb;

 self.autoSwitch=studioToggle(@"Turn on with the speakers",self,@selector(autoChanged:));self.autoSwitch.frame=NSMakeRect(24,724,230,26);[v addSubview:self.autoSwitch];
 self.loginSwitch=studioToggle(@"Open at login",self,@selector(loginChanged:));self.loginSwitch.frame=NSMakeRect(270,724,150,26);[v addSubview:self.loginSwitch];
 self.loginStatus=studioText(@"",11,NSFontWeightRegular,SOFT,NSMakeRect(424,729,216,18),v);
 self.health=studioText(@"Closing this window keeps the sound on. Nothing is recorded.",11,NSFontWeightRegular,SOFT,NSMakeRect(26,758,W-52,18),v);

 NSUserDefaults *prefs=[NSUserDefaults standardUserDefaults];
 NSMutableDictionary *first=[@{@"smoothBass":@15,@"smoothVoice":@119,@"smoothSpace":@114,@"smoothDetail":@0,@"smoothSeparation":@0,@"smoothBridge":@100,@"smoothAuto":@NO,@"studioListen":@(SLOT_A)} mutableCopy];
 for(int i=0;i<P_N;i++)first[@(knobs[i].key)]=@(knobs[i].start);
 [prefs registerDefaults:first];
 // Classic is kept exactly as you last had it.
 atomic_store(&bassPct,(int)fmax(0,fmin(125,[prefs integerForKey:@"smoothBass"])));
 atomic_store(&voicePct,(int)fmax(0,fmin(125,[prefs integerForKey:@"smoothVoice"])));
 atomic_store(&spacePct,(int)fmax(0,fmin(125,[prefs integerForKey:@"smoothSpace"])));
 atomic_store(&detailPct,(int)fmax(0,fmin(100,[prefs integerForKey:@"smoothDetail"])));
 atomic_store(&maskPct,(int)fmax(0,fmin(100,[prefs integerForKey:@"smoothSeparation"])));
 atomic_store(&bridgePct,(int)fmax(0,fmin(100,[prefs integerForKey:@"smoothBridge"])));
 for(int i=0;i<P_N;i++)self.sliders[i].doubleValue=[prefs integerForKey:@(knobs[i].key)];
 [self knobs:nil];
 [self hear:(int)fmax(0,fmin(SLOT_A,[prefs integerForKey:@"studioListen"]))];[self showEar];
 self.autoEnabled=[prefs boolForKey:@"smoothAuto"];self.autoSwitch.state=self.autoEnabled?NSControlStateValueOn:NSControlStateValueOff;
 self.pending=self.autoEnabled;[self showPower];
 [self refreshLogin];
 NSNotificationCenter *nc=NSWorkspace.sharedWorkspace.notificationCenter;
 [nc addObserver:self selector:@selector(willSleep:) name:NSWorkspaceWillSleepNotification object:nil];
 [nc addObserver:self selector:@selector(didWake:) name:NSWorkspaceDidWakeNotification object:nil];
 [self.window makeFirstResponder:nil];[self.window makeKeyAndOrderFront:nil];[NSApp activateIgnoringOtherApps:YES];
 [NSTimer scheduledTimerWithTimeInterval:.5 target:self selector:@selector(tick:) userInfo:nil repeats:YES];
}
- (void)refreshLogin{
 SMAppServiceStatus st=SMAppService.mainAppService.status;
 self.loginSwitch.state=(st==SMAppServiceStatusEnabled||st==SMAppServiceStatusRequiresApproval)?NSControlStateValueOn:NSControlStateValueOff;
 self.loginStatus.stringValue=st==SMAppServiceStatusRequiresApproval?@"Approve it in System Settings":@"";
}
- (void)loginChanged:(id)sender{
 NSError *err=nil;BOOL ok;
 if(self.loginSwitch.state==NSControlStateValueOn)ok=[SMAppService.mainAppService registerAndReturnError:&err];
 else ok=[SMAppService.mainAppService unregisterAndReturnError:&err];
 [self refreshLogin];
 if(!ok&&err)self.loginStatus.stringValue=err.localizedDescription;
}
- (void)autoChanged:(id)sender{
 self.autoEnabled=self.autoSwitch.state==NSControlStateValueOn;
 [[NSUserDefaults standardUserDefaults] setBool:self.autoEnabled forKey:@"smoothAuto"];
 self.pending=self.autoEnabled;self.stableTicks=0;self.lastAutoOutput=0;[self showPower];
}
- (void)willSleep:(NSNotification*)n{self.sleeping=YES;if(started)[self stopped:@"Paused while your Mac sleeps."];}
- (void)didWake:(NSNotification*)n{self.sleeping=NO;self.pending=self.autoEnabled;self.lastAutoOutput=0;self.stableTicks=0;}
// While an automatic start is on its way the button must not offer Start: it would turn
// into Stop under the pointer, and the click would switch everything off.
- (void)showPower{
 BOOL coming=!started&&self.pending&&isBuiltInSpeaker(defaultOutput());
 self.power.title=started?@"Stop":coming?@"Starting…":@"Start";self.power.enabled=!coming;
}
- (void)toggle:(id)sender{
 if(started){
   self.autoEnabled=NO;self.pending=NO;self.autoSwitch.state=NSControlStateValueOff;
   [[NSUserDefaults standardUserDefaults]setBool:NO forKey:@"smoothAuto"];
   [self stopped:@"Off. Your Mac sounds the way Apple tuned it."];return;
 }
 if(sender){self.autoEnabled=YES;self.autoSwitch.state=NSControlStateValueOn;[[NSUserDefaults standardUserDefaults]setBool:YES forKey:@"smoothAuto"];}
 self.status.stringValue=@"Starting. macOS may ask to allow system audio.";[self.status displayIfNeeded];
 NSString *error=startAudio();self.pending=NO;
 if(error){self.status.stringValue=error;[self showPower];return;}
 self.lastFrames=0;self.stalled=0;self.silentTicks=0;self.prevGaps=self.prevMisses=self.prevOverloads=0;
 [self showPower];self.status.stringValue=@"On. Waiting for music.";[self arm];
 if(!sender){self.power.enabled=NO;dispatch_after(dispatch_time(DISPATCH_TIME_NOW,NSEC_PER_SEC*3/2),dispatch_get_main_queue(),^{self.power.enabled=YES;});}
}
// Keep every comparable sound warmed up while the window is open; otherwise run one.
- (void)arm{
 unsigned m=1u<<atomic_load(&bus.active);
 if(ear.stage==EAR_TUNE)m|=1u<<SLOT_A|1u<<SLOT_B;
 else if(self.cycle.lit||(self.window.isVisible&&!self.window.isMiniaturized))m|=(1u<<SLOTS)-1;
 atomic_store(&bus.armed,m);
 atomic_store(&bus.matched,self.cycle.lit||ear.stage==EAR_TUNE||ear.stage==EAR_PROOF);
}
- (void)hear:(int)slot{
 atomic_store(&bus.active,slot);[self arm];
 BOOL blind=ear.stage==EAR_TUNE||ear.stage==EAR_PROOF;
 for(StudioPill *b in self.listen)b.lit=!blind&&b.tag==slot;
}
- (void)listen:(NSButton*)b{
 if(self.cycle.lit)[self toggleCycle:nil];
 [self hear:(int)b.tag];[[NSUserDefaults standardUserDefaults]setInteger:b.tag forKey:@"studioListen"];
}
- (void)toggleCycle:(id)sender{
 BOOL on=!self.cycle.lit;self.cycle.lit=on;self.cycleTicks=0;
 [self hear:on?SLOT_ORIGINAL:(int)[[NSUserDefaults standardUserDefaults]integerForKey:@"studioListen"]];
}
- (void)knobs:(id)sender{
 for(int i=0;i<P_N;i++){
  int x=(int)lround(self.sliders[i].doubleValue);atomic_store(&tuneA.v[i],x);
  self.readouts[i].stringValue=i==P_WARM?(x==50?@"0":[NSString stringWithFormat:@"%+d",x-50]):[NSString stringWithFormat:@"%d",x];
  if(sender)[[NSUserDefaults standardUserDefaults]setInteger:x forKey:@(knobs[i].key)];
 }
 // Moving a slider means you want to hear it.
 if([sender isKindOfClass:NSSlider.class]&&atomic_load(&bus.active)!=SLOT_A)[self listen:self.listen[SLOT_A]];
}
- (void)setSound:(const int*)p{for(int i=0;i<P_N;i++)self.sliders[i].doubleValue=p[i];[self knobs:self];}
- (void)resetTune:(id)sender{int p[P_N];for(int i=0;i<P_N;i++)p[i]=knobs[i].start;[self setSound:p];}
- (void)undoTuning:(id)sender{[self setSound:beforeTuning];canUndo=NO;self.undo.enabled=NO;}

// ---------- ear tuning ----------
- (void)earButton:(NSButton*)b{
 if(b.tag==6){
  if(!started){self.earText.stringValue=@"Click Start first, then play a song you know well.";return;}
  if(self.cycle.lit)[self toggleCycle:nil];
  int p[P_N];for(int i=0;i<P_N;i++)p[i]=beforeTuning[i]=atomic_load(&tuneA.v[i]);
  earBegin(&ear,p,arc4random());[self earRound];return;
 }
 if(b.tag<2){[self earHear:(int)b.tag+1];return;}
 if(b.tag==5){
  if(ear.stage==EAR_TUNE){earFinishTuning(&ear,(int)arc4random_uniform(2));[self earKeep];[self earRound];}
  else{ear.stage=ear.proof?EAR_DONE:EAR_IDLE;[self earEnd];}
  return;
 }
 int was=ear.stage;
 earVote(&ear,b.tag==2?1:b.tag==4?2:EAR_SAME,(int)arc4random_uniform(2));
 if(was==EAR_TUNE)[self earKeep];
 if(ear.stage==EAR_DONE)[self earEnd];else [self earRound];
}
- (void)earKeep{
 BOOL moved=NO;for(int i=0;i<P_N;i++)moved|=ear.best[i]!=beforeTuning[i];
 [self setSound:ear.best];canUndo=moved;
}
- (int)earSlot:(int)which{
 BOOL first=which==1;
 if(ear.stage==EAR_TUNE)return first==(ear.candFirst!=0)?SLOT_B:SLOT_A;
 return first==(ear.candFirst!=0)?SLOT_A:(ear.proofOrder[ear.proof]?SLOT_CLASSIC:SLOT_ORIGINAL);
}
- (void)earHear:(int)which{
 heard|=which;[self hear:[self earSlot:which]];
 for(int i=0;i<2;i++)self.earButtons[i].lit=i+1==which;
 for(int i=2;i<5;i++)self.earButtons[i].enabled=heard==3;
}
- (void)earRound{
 if(ear.stage==EAR_TUNE){for(int i=0;i<P_N;i++)atomic_store(&tuneB.v[i],ear.cand[i]);atomic_store(&bus.reset,1u<<SLOT_A|1u<<SLOT_B);}
 heard=0;[self showEar];[self earHear:1];
}
- (void)earEnd{[self hear:SLOT_A];[[NSUserDefaults standardUserDefaults]setInteger:SLOT_A forKey:@"studioListen"];[self showEar];}
- (void)showEar{
 BOOL busy=ear.stage==EAR_TUNE||ear.stage==EAR_PROOF;
 for(int i=0;i<6;i++)self.earButtons[i].hidden=!busy;
 self.earButtons[6].hidden=busy;self.earButtons[6].title=ear.stage==EAR_DONE?@"Tune again":@"Find my golden ratio";
 // During a blind test nothing on screen may give the answer away.
 for(NSView *c in @[self.compareCard,self.soundCard])c.alphaValue=busy?.3:1;
 for(NSButton *b in self.listen)b.enabled=!busy;
 for(NSSlider *s in self.sliders)s.enabled=!busy;
 self.cycle.enabled=self.reset.enabled=!busy;self.undo.enabled=canUndo&&!busy;self.curve.hidden=busy;
 // The number keys follow whichever pair of buttons is in use.
 for(int i=0;i<3;i++)self.listen[i].keyEquivalent=busy?@"":[NSString stringWithFormat:@"%d",i+1];
 for(int i=0;i<2;i++)self.earButtons[i].keyEquivalent=busy?[NSString stringWithFormat:@"%d",i+1]:@"";
 if(ear.stage==EAR_TUNE){
  self.earTitle.stringValue=[NSString stringWithFormat:@"Round %d. Which sounds better?",ear.round];
  self.earText.stringValue=@"Switch between 1 and 2 as often as you like (keys 1 and 2), then choose. Usually 12 to 20 rounds. Finish keeps what you have so far.";
 }else if(ear.stage==EAR_PROOF){
  self.earTitle.stringValue=[NSString stringWithFormat:@"Blind check %d of %d. Which sounds better?",ear.proof+1,EAR_PROOFS];
  self.earText.stringValue=@"Your tuning is saved. This checks it against Original and Classic without telling you which is which.";
 }else if(ear.stage==EAR_DONE){
  int won=ear.hits[0]+ear.hits[1];
  self.earTitle.stringValue=[NSString stringWithFormat:@"You picked your tuning %d of %d times.",won,ear.proof];
  self.earText.stringValue=[NSString stringWithFormat:@"%d against Original, %d against Classic, %d ties. %@",ear.hits[0],ear.hits[1],ear.ties,
   ear.proof<EAR_PROOFS?@"The check was cut short, so treat this as a hint.":won>=5?@"That is a clear preference, not luck.":won>=3?@"That is close enough to be chance. Try again with another song.":@"You preferred the others. Undo ear tuning, or try again with another song."];
 }else{
  self.earTitle.stringValue=@"Find your golden ratio";
  self.earText.stringValue=@"Play a song you know well. You compare two hidden versions at a time and pick the better one, and your choices set the sliders. About five minutes.";
 }
}

- (void)stopped:(NSString*)message{
 stopAudio();if(ear.stage==EAR_TUNE||ear.stage==EAR_PROOF){ear.stage=EAR_IDLE;[self earEnd];}
 if(self.cycle.lit)[self toggleCycle:nil];
 self.curve.live=NO;self.curve.needsDisplay=YES;self.power.title=@"Start";self.power.enabled=YES;self.status.stringValue=message;
 self.health.stringValue=@"Closing this window keeps the sound on. Nothing is recorded.";
}
- (void)tick:(NSTimer*)timer{
 if(++self.loginRefreshTicks>=10){self.loginRefreshTicks=0;[self refreshLogin];}
 if(self.sleeping)return;
 if(!started){
   if(!self.autoEnabled)return;
   AudioObjectID d=defaultOutput();
   if(d!=self.lastAutoOutput){self.lastAutoOutput=d;self.stableTicks=0;self.pending=YES;}
   if(self.pending&&isBuiltInSpeaker(d)&&++self.stableTicks>=3){self.pending=NO;[self toggle:nil];}
   else if(self.pending&&!isBuiltInSpeaker(d))self.status.stringValue=@"Waiting for the built-in speakers. Other outputs are unchanged.";
   if(!started)[self showPower];
   return;
 }
 if(defaultOutput()!=speaker){[self stopped:@"Output changed. Waiting for the built-in speakers."];self.pending=self.autoEnabled;self.lastAutoOutput=0;self.stableTicks=0;return;}
 readVolume(speaker);[self arm];
 unsigned int g=atomic_load(&sampleGaps),m=atomic_load(&deadlineMiss),o=atomic_load(&deviceOverloads);
 BOOL burst=(g-self.prevGaps>=3||m-self.prevMisses>=3||o-self.prevOverloads>=3);
 unsigned int fresh=(g-self.prevGaps)+(m-self.prevMisses)+(o-self.prevOverloads);
 self.prevGaps=g;self.prevMisses=m;self.prevOverloads=o;
 // Three faults within about half a minute mean this Mac needs bigger chunks right now:
 // a little more delay, no crackle. Only at the largest size does a burst mean trouble.
 if(self.settle>0){self.settle--;fresh=0;burst=NO;}
 self.recentFaults=fmin(6,self.recentFaults*.97+fresh);
 if(self.recentFaults>=2.5&&chunk<CHUNK_MAX){setChunk(chunk*2);self.recentFaults=0;self.settle=4;burst=NO;}
 // Isolated discontinuities over hours do not permanently disable a healthy
 // session; a cluster of recent faults still immediately restores direct audio.
 if(burst){[self stopped:@"Audio timing problem, so the original sound is back. Click Start to retry."];return;}
 if(atomic_load(&tuner.fault)){[self stopped:@"Unsupported channel layout, so the original sound is back."];return;}
 unsigned long f=atomic_load(&tuner.frames);
 self.stalled=f==self.lastFrames?self.stalled+1:0;self.lastFrames=f;
 if(self.stalled>16){[self stopped:@"No audio arrived, so the original sound is back. Check permission."];return;}
 // Without permission macOS hands over silence, which would mute the Mac. Step aside.
 if(!atomic_load(&tuner.signal)){
  self.silentTicks=othersPlaying()?self.silentTicks+1:0;
  if(self.silentTicks>40){[self stopped:@"macOS is not sharing the sound. Allow Smooth Studio under Privacy & Security, System Audio Recording, then click Start."];return;}
  self.status.stringValue=@"On. Waiting for music.";
 }else{
  static NSString *const say[]={@"On. Playing the original, untouched sound.",@"On. Playing the Classic sound.",@"On. Playing your Studio sound."};
  int s=atomic_load(&bus.active);BOOL blind=ear.stage==EAR_TUNE||ear.stage==EAR_PROOF;
  self.status.stringValue=blind?@"On. Blind test running.":say[s>SLOT_A?SLOT_A:s];
 }
 if(self.cycle.lit&&++self.cycleTicks>=8){self.cycleTicks=0;[self hear:(atomic_load(&bus.active)+1)%3];}
 self.curve.live=YES;self.curve.needsDisplay=YES;
 self.health.stringValue=[NSString stringWithFormat:@"Peak load %.1f%%  ·  dropouts %u  ·  Studio level %+.1f dB  ·  speaker volume %.0f dB  ·  delay %.0f ms",atomic_load(&maxBudgetPermille)/10.,m+g,atomic_load(&bus.matched)?bus.easeDb:bus.driveDb,atomic_load(&volumeTenths)/10.,atomic_load(&routeTenths)/10.+7];
}
- (void)applicationWillTerminate:(NSNotification*)notice{stopAudio();}
- (BOOL)applicationShouldTerminateAfterLastWindowClosed:(NSApplication*)sender{return NO;}
- (BOOL)applicationShouldHandleReopen:(NSApplication*)sender hasVisibleWindows:(BOOL)flag{if(self.window.isMiniaturized)[self.window deminiaturize:nil];[self.window makeKeyAndOrderFront:nil];return YES;}
@end
int main(int argc,const char **argv){
 if(argc==2&&!strcmp(argv[1],"--self-test")){int r=selftest();return r?r:studioSelfTest();}
 @autoreleasepool{
  NSApplication *a=[NSApplication sharedApplication];a.activationPolicy=NSApplicationActivationPolicyRegular;
  NSMenu *bar=[NSMenu new];NSMenuItem *appItem=[NSMenuItem new];[bar addItem:appItem];
  NSMenu *appMenu=[NSMenu new];[appMenu addItemWithTitle:@"Quit Smooth Studio" action:@selector(terminate:) keyEquivalent:@"q"];appItem.submenu=appMenu; NSMenuItem *winItem=[NSMenuItem new];[bar addItem:winItem];NSMenu *winMenu=[[NSMenu alloc]initWithTitle:@"Window"];[winMenu addItemWithTitle:@"Minimize" action:@selector(performMiniaturize:) keyEquivalent:@"m"];winItem.submenu=winMenu; a.windowsMenu=winMenu;a.mainMenu=bar;
  App *delegate=[App new];a.delegate=delegate;[a run];
 }return 0;
}
