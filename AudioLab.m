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
static Engine eng, fuller, immersive, clear, front, natural, focus, spatial, tuner;
static _Atomic int warmthPct=75, clarityPct=85;
static _Atomic int bassPct=15,voicePct=119,spacePct=114,detailPct=0,maskPct=0,bridgePct=100;
static _Atomic int selectedProfile, compareOriginal;
static double dryMix, dryPower, wetPower, powerSmooth, compareGain, wetCompareGain;
static _Atomic int estimateMilli, dryTrimMilli, wetTrimMilli;
static double profileWeights[9], profileSmooth;
static double clockNanos, expectedSample;
static BOOL sampleKnown, overloadListener;
static _Atomic unsigned int maxBudgetPermille, deadlineMiss, sampleGaps, deviceOverloads;
static AudioObjectPropertyAddress overloadAddr={kAudioDeviceProcessorOverload,kAudioObjectPropertyScopeGlobal,kAudioObjectPropertyElementMain};
static OSStatus overListener(AudioObjectID id,UInt32 count,const AudioObjectPropertyAddress *pa,void *ctx){
 atomic_fetch_add_explicit(&deviceOverloads,1,memory_order_relaxed);return noErr;
}
static _Atomic int guardMilli;
static AudioObjectID tap=0, aggregate=0, speaker=0;
static AudioDeviceIOProcID proc=NULL;
static BOOL started=NO;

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
 if(it&&(it->mFlags&kAudioTimeStampSampleTimeValid)){
   if(sampleKnown&&fabs(it->mSampleTime-expectedSample)>1.)atomic_fetch_add_explicit(&sampleGaps,1,memory_order_relaxed);
   expectedSample=it->mSampleTime+a.n; sampleKnown=YES;
 }
 Engine *profiles[]={&eng,&fuller,&immersive,&clear,&front,&natural,&focus,&spatial,&tuner};
 int chosen=atomic_load_explicit(&selectedProfile,memory_order_relaxed);
 if(chosen<0||chosen>8)chosen=0;
 int orig=atomic_load_explicit(&compareOriginal,memory_order_relaxed);
 double trim=atomic_load_explicit(&dryTrimMilli,memory_order_relaxed)/1000.0;
 double wetTrim=atomic_load_explicit(&wetTrimMilli,memory_order_relaxed)/1000.0;
 for(UInt32 i=0;i<a.n;i++){
  float l=a.l[i*a.stride],r=a.r[i*a.stride],ol,orr;
  if(fabsf(l)>1e-5||fabsf(r)>1e-5)audible=YES;
  double ml=0,mr=0,total=0;
  // One selected engine in steady state; only a brief crossfade uses the old one.
  for(int k=0;k<9;k++){
    double w=profileWeights[k]+profileSmooth*((k==chosen?1.:0.)-profileWeights[k]);
    if(k!=chosen&&w<.00001)w=0;
    profileWeights[k]=w;
    if(w==0)continue;
    float pl,pr;render(profiles[k],l,r,&pl,&pr);
    ml+=w*pl;mr+=w*pr;total+=w;
  }
  ol=total>0?(float)(ml/total):0;orr=total>0?(float)(mr/total):0;
  // A/B is a short convex crossfade between the dry mix and selected DSP.
  dryMix+=profileSmooth*((orig?1.:0.)-dryMix);
  double dl=isfinite(l)?fmax(-1,fmin(1,l)):0,dr=isfinite(r)?fmax(-1,fmin(1,r)):0;
  dryPower+=powerSmooth*(.5*(dl*dl+dr*dr)-dryPower);
  wetPower+=powerSmooth*(.5*(ol*ol+orr*orr)-wetPower);
  compareGain+=profileSmooth*(trim-compareGain);
  wetCompareGain+=profileSmooth*(wetTrim-wetCompareGain);
  dl*=compareGain; dr*=compareGain;ol*=wetCompareGain;orr*=wetCompareGain;
  b.l[i*b.stride]=(float)((1-dryMix)*ol+dryMix*dl);
  b.r[i*b.stride]=(float)((1-dryMix)*orr+dryMix*dr);
 }
 if(audible)atomic_store(&e->signal,1);
 double ratio=dryPower>1e-8?sqrt(wetPower/dryPower):1;
 atomic_store_explicit(&estimateMilli,(int)(1000*fmax(.25,fmin(4,ratio))),memory_order_relaxed);
 int which=atomic_load_explicit(&selectedProfile,memory_order_relaxed);
 double g=which==0?eng.limiter:which==1?fuller.limiter:which==2?immersive.limiter:which==3?clear.limiter:which==4?front.limiter:which==5?natural.limiter:which==6?focus.limiter:which==7?spatial.limiter:tuner.limiter;
 atomic_store_explicit(&guardMilli,(int)(g*1000),memory_order_relaxed);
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
static void stopAudio(void){
 if(aggregate&&proc&&started)AudioDeviceStop(aggregate,proc);
 started=NO;
 if(aggregate&&proc)AudioDeviceDestroyIOProcID(aggregate,proc);
 proc=NULL;
 if(aggregate&&overloadListener)AudioObjectRemovePropertyListener(aggregate,&overloadAddr,overListener,NULL);overloadListener=NO;
 if(aggregate)AudioHardwareDestroyAggregateDevice(aggregate);aggregate=0;
 if(tap)AudioHardwareDestroyProcessTap(tap);tap=0;speaker=0;
}
static NSString *startAudio(int mode){
 if(started)return nil;
 speaker=defaultOutput();
 if(!speaker)return @"No default output device.";
 UInt32 transport=0;
 if(prop(speaker,kAudioDevicePropertyTransportType,kAudioObjectPropertyScopeGlobal,&transport,sizeof(transport))||transport!=kAudioDeviceTransportTypeBuiltIn){stopAudio();return @"Select your MacBook's built-in speakers first.";}
 CFStringRef uid=NULL, name=NULL;
 OSStatus err=prop(speaker,kAudioDevicePropertyDeviceUID,kAudioObjectPropertyScopeGlobal,&uid,sizeof(uid));
 if(err||!uid){stopAudio();return @"Could not read speaker device.";}
 prop(speaker,kAudioObjectPropertyName,kAudioObjectPropertyScopeGlobal,&name,sizeof(name));
 NSString *uidString=CFBridgingRelease(uid);
 NSString *nameString=name?CFBridgingRelease(name):@"";
 if(![nameString.lowercaseString containsString:@"speaker"]){stopAudio();return @"This profile is limited to the built-in speakers.";}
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
 if(err||!stereoFloat(inFmt)||fabs(inFmt.mSampleRate-outFmt.mSampleRate)>.1){NSString *detail=[NSString stringWithFormat:@"Format mismatch: tap %.0f Hz/%u ch/%u bits; speakers %.0f Hz/%u ch/%u bits (err %d). Direct retained.",inFmt.mSampleRate,inFmt.mChannelsPerFrame,inFmt.mBitsPerChannel,outFmt.mSampleRate,outFmt.mChannelsPerFrame,outFmt.mBitsPerChannel,(int)err];stopAudio();return detail;}
 setupDSP(&eng,inFmt.mSampleRate,0);
 setupDSP(&fuller,inFmt.mSampleRate,1);
 setupDSP(&immersive,inFmt.mSampleRate,2);
 setupDSP(&clear,inFmt.mSampleRate,3);
 setupDSP(&front,inFmt.mSampleRate,4);
 setupDSP(&natural,inFmt.mSampleRate,5);
 setupDSP(&focus,inFmt.mSampleRate,6);
 setupDSP(&spatial,inFmt.mSampleRate,7);
 setupDSP(&tuner,inFmt.mSampleRate,8);
 atomic_store(&selectedProfile,mode); atomic_store(&compareOriginal,0); dryMix=0; dryPower=wetPower=0; compareGain=wetCompareGain=1; atomic_store(&estimateMilli,1000); atomic_store(&dryTrimMilli,1000);atomic_store(&wetTrimMilli,1000); powerSmooth=1-exp(-1.0/(2.0*inFmt.mSampleRate));
 for(int k=0;k<9;k++)profileWeights[k]=(k==mode?1.:0.);
 profileSmooth=1-exp(-1.0/(.035*inFmt.mSampleRate));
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
 err=AudioDeviceCreateIOProcID(aggregate,io,&eng,&proc);
 if(err||!proc){stopAudio();return [NSString stringWithFormat:@"Audio callback failed (%d).",(int)err];}
 err=AudioDeviceStart(aggregate,proc);
 if(err){stopAudio();return [NSString stringWithFormat:@"Could not start audio (%d). Check permission.",(int)err];}
 started=YES;
 return nil;
}
static NSColor *studioColor(CGFloat r,CGFloat g,CGFloat b){return [NSColor colorWithSRGBRed:r green:g blue:b alpha:1];}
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
@interface App : NSObject <NSApplicationDelegate>
@property NSWindow *window;
@property NSTextField *status;
@property NSTextField *health;
@property NSButton *button;
@property NSButton *ab;
@property NSButton *match;
@property NSSlider *warm;
@property NSSlider *detail;
@property NSSlider *space;
@property NSTextField *values;
@property NSSlider *micro;
@property NSSlider *separation;
@property NSSlider *bridge;
@property NSPopUpButton *preset;
@property NSDate *begin;
@property unsigned long lastFrames;
@property int stalled;
@property BOOL autoEnabled, pending, sleeping;
@property AudioObjectID lastAutoOutput;
@property int stableTicks;
@property NSButton *autoSwitch, *loginSwitch;
@property NSTextField *loginStatus;
@property NSArray<NSTextField*> *valueLabels;
@property unsigned int prevGaps,prevMisses,prevOverloads;
@property int loginRefreshTicks;
@end
@implementation App
- (void)applicationDidFinishLaunching:(NSNotification*)n {
 self.window=[[NSWindow alloc]initWithContentRect:NSMakeRect(0,0,640,610) styleMask:NSWindowStyleMaskTitled|NSWindowStyleMaskClosable|NSWindowStyleMaskMiniaturizable backing:NSBackingStoreBuffered defer:NO];
 self.window.releasedWhenClosed=NO;self.window.title=@"Smooth Studio"; [self.window center];
 self.window.appearance=[NSAppearance appearanceNamed:NSAppearanceNameDarkAqua];
 self.window.backgroundColor=[NSColor colorWithSRGBRed:.055 green:.056 blue:.09 alpha:1.];
 NSView *v=self.window.contentView;v.wantsLayer=YES;v.layer.backgroundColor=self.window.backgroundColor.CGColor;
 for(NSValue *value in @[[NSValue valueWithRect:NSMakeRect(20,192,600,263)],[NSValue valueWithRect:NSMakeRect(20,29,600,150)]]){
  NSView *card=[[NSView alloc]initWithFrame:value.rectValue];card.wantsLayer=YES;
  card.layer.backgroundColor=[NSColor colorWithSRGBRed:.105 green:.11 blue:.16 alpha:1.].CGColor;
  card.layer.cornerRadius=17;card.layer.borderWidth=1;card.layer.borderColor=[NSColor colorWithSRGBRed:.28 green:.27 blue:.40 alpha:1.].CGColor;
  [v addSubview:card];
 }
 NSImageView *mark=[[NSImageView alloc]initWithFrame:NSMakeRect(29,517,72,72)];
 mark.image=[[NSImage alloc]initWithContentsOfFile:[[NSBundle mainBundle]pathForResource:@"AudioLab" ofType:@"icns"]];
 mark.imageScaling=NSImageScaleProportionallyUpOrDown;[v addSubview:mark];
 NSTextField *h=[NSTextField labelWithString:@"Smooth Studio"];
 h.font=[NSFont systemFontOfSize:29 weight:NSFontWeightSemibold];h.textColor=[NSColor colorWithSRGBRed:.84 green:.81 blue:1 alpha:1];h.frame=NSMakeRect(117,550,485,39);[v addSubview:h];
 NSTextField *sub=[NSTextField wrappingLabelWithString:@"Your listening space, reshaped. Built-in Mac speakers.\nSettings saved automatically • no audio is recorded."];
 sub.font=[NSFont systemFontOfSize:14];sub.frame=NSMakeRect(118,507,478,41);[v addSubview:sub];
 self.preset=[[NSPopUpButton alloc]initWithFrame:NSMakeRect(26,467,307,31) pullsDown:NO];
 [self.preset addItemsWithTitles:@[@"Smooth Studio"]];[self.preset selectItemAtIndex:0];
 NSTextField *presetLabel=[NSTextField labelWithString:@"SMOOTH STUDIO   /   LIVE PRESET"];
 presetLabel.font=[NSFont systemFontOfSize:13 weight:NSFontWeightSemibold];presetLabel.textColor=studioColor(.68,.87,.82);presetLabel.frame=NSMakeRect(35,473,310,22);[v addSubview:presetLabel];
 self.match=studioToggle(@"Match A/B levels",self,@selector(matchChanged:));
 self.match.state=NSControlStateValueOff;self.match.frame=NSMakeRect(354,467,255,31);[v addSubview:self.match];
 NSTextField *w=[NSTextField labelWithString:@"Bass texture"];w.font=[NSFont boldSystemFontOfSize:16];w.frame=NSMakeRect(36,414,140,24);[v addSubview:w];
 self.warm=studioSlider(15,0,125,self,@selector(knobs:));self.warm.continuous=YES;self.warm.frame=NSMakeRect(172,412,375,26);[self.warm setAccessibilityLabel:@"Bass texture"];[v addSubview:self.warm];
 NSTextField *c=[NSTextField labelWithString:@"Vocal focus"];c.font=[NSFont boldSystemFontOfSize:16];c.frame=NSMakeRect(36,378,140,24);[v addSubview:c];
 self.detail=studioSlider(119,0,125,self,@selector(knobs:));self.detail.continuous=YES;self.detail.frame=NSMakeRect(172,376,375,26);[self.detail setAccessibilityLabel:@"Vocal focus"];[v addSubview:self.detail];
 NSTextField *sp=[NSTextField labelWithString:@"Stereo space"];sp.font=[NSFont boldSystemFontOfSize:16];sp.frame=NSMakeRect(36,342,140,24);[v addSubview:sp];
 self.space=studioSlider(114,0,125,self,@selector(knobs:));self.space.continuous=YES;self.space.frame=NSMakeRect(172,340,375,26);[self.space setAccessibilityLabel:@"Stereo space"];[v addSubview:self.space];
 NSTextField *mt=[NSTextField labelWithString:@"Microdetail"];mt.font=[NSFont boldSystemFontOfSize:16];mt.frame=NSMakeRect(36,306,140,24);[v addSubview:mt];
 self.micro=studioSlider(0,0,100,self,@selector(knobs:));self.micro.continuous=YES;self.micro.frame=NSMakeRect(172,304,375,26);[self.micro setAccessibilityLabel:@"Microdetail"];[v addSubview:self.micro];
 NSTextField *se=[NSTextField labelWithString:@"Separation"];se.font=[NSFont boldSystemFontOfSize:16];se.frame=NSMakeRect(36,270,140,24);[v addSubview:se];
 self.separation=studioSlider(0,0,100,self,@selector(knobs:));self.separation.continuous=YES;self.separation.frame=NSMakeRect(172,268,375,26);[self.separation setAccessibilityLabel:@"Separation"];[v addSubview:self.separation];
 NSTextField *vb=[NSTextField labelWithString:@"Vocal bridge"];vb.font=[NSFont boldSystemFontOfSize:16];vb.frame=NSMakeRect(36,234,140,24);[v addSubview:vb];
 self.bridge=studioSlider(100,0,100,self,@selector(knobs:));self.bridge.continuous=YES;self.bridge.frame=NSMakeRect(172,232,375,26);[self.bridge setAccessibilityLabel:@"Vocal bridge"];[v addSubview:self.bridge];
 NSMutableArray *readouts=[NSMutableArray array];
 NSArray *sliders=@[self.warm,self.detail,self.space,self.micro,self.separation,self.bridge];
 NSArray *tips=@[@"Adds audible overtones to the deepest bass; lower if harsh.",@"Balances vocal body and articulation.",@"Expands existing stereo-side detail; does not synthesize a surround mix.",@"Lifts short instrument attacks. Off for Smooth Studio.",@"Reduces competing low-mid sound dynamically. Off for Smooth Studio.",@"Restores the lower vocal presence band."];
 for(int i=0;i<6;i++){
   NSSlider *slider=sliders[i];slider.toolTip=tips[i];
   NSTextField *num=[NSTextField labelWithString:@""];num.alignment=NSTextAlignmentRight;num.font=[NSFont monospacedDigitSystemFontOfSize:15 weight:NSFontWeightSemibold];
   num.textColor=[NSColor colorWithSRGBRed:.71 green:.87 blue:1 alpha:1];
   num.frame=NSMakeRect(553,slider.frame.origin.y+2,53,24);[v addSubview:num];[readouts addObject:num];
 }
 self.valueLabels=readouts;
 self.values=[NSTextField labelWithString:@"Personal sound • saved"];self.values.font=[NSFont monospacedDigitSystemFontOfSize:14 weight:NSFontWeightMedium];self.values.textColor=[NSColor colorWithSRGBRed:.75 green:.83 blue:.99 alpha:1];self.values.frame=NSMakeRect(36,200,336,24);[v addSubview:self.values];
 NSButton *reset=[NSButton buttonWithTitle:@"Restore Smooth Studio" target:self action:@selector(resetTune:)];reset.frame=NSMakeRect(379,198,225,28);[v addSubview:reset];
 self.autoSwitch=studioToggle(@"Auto-enable speakers",self,@selector(autoChanged:));self.autoSwitch.frame=NSMakeRect(34,140,260,28);[v addSubview:self.autoSwitch];
 self.loginSwitch=studioToggle(@"Open at login",self,@selector(loginChanged:));self.loginSwitch.frame=NSMakeRect(340,140,265,28);[v addSubview:self.loginSwitch];
 self.loginStatus=[NSTextField labelWithString:@"Login: not registered"];self.loginStatus.font=[NSFont systemFontOfSize:12];self.loginStatus.frame=NSMakeRect(385,122,220,19);[v addSubview:self.loginStatus];
 self.button=[NSButton buttonWithTitle:@"Start processing" target:self action:@selector(toggle:)];
 self.button.bezelStyle=NSBezelStyleRounded;self.button.frame=NSMakeRect(34,94,276,32);[v addSubview:self.button];
 self.ab=[NSButton buttonWithTitle:@"A/B • Hear original" target:self action:@selector(compare:)];
 self.ab.bezelStyle=NSBezelStyleRounded;self.ab.frame=NSMakeRect(322,94,282,32);self.ab.enabled=NO;[v addSubview:self.ab];
 self.status=[NSTextField wrappingLabelWithString:@"OFF • Start once and allow System Audio Recording when macOS asks."];
 self.status.font=[NSFont systemFontOfSize:14 weight:NSFontWeightMedium];self.status.textColor=[NSColor colorWithSRGBRed:.63 green:.96 blue:.83 alpha:1];self.status.frame=NSMakeRect(36,54,560,32);[v addSubview:self.status];
 self.health=[NSTextField labelWithString:@"Route health • off"];self.health.font=[NSFont monospacedDigitSystemFontOfSize:12 weight:NSFontWeightRegular];self.health.frame=NSMakeRect(36,37,565,19);[v addSubview:self.health];
 NSTextField *note=[NSTextField labelWithString:@"Close window keeps audio running. Stop disables auto processing."];
 note.textColor=NSColor.secondaryLabelColor;note.frame=NSMakeRect(26,4,590,22);[v addSubview:note];
 NSUserDefaults *prefs=[NSUserDefaults standardUserDefaults];
 [prefs registerDefaults:@{@"smoothBass":@15,@"smoothVoice":@119,@"smoothSpace":@114,@"smoothDetail":@0,@"smoothSeparation":@0,@"smoothBridge":@100,@"smoothAuto":@NO,@"smoothProfile":@8}];
 self.warm.doubleValue=fmax(0,fmin(125,[prefs integerForKey:@"smoothBass"]));
 self.detail.doubleValue=fmax(0,fmin(125,[prefs integerForKey:@"smoothVoice"]));
 self.space.doubleValue=fmax(0,fmin(125,[prefs integerForKey:@"smoothSpace"]));
 self.micro.doubleValue=fmax(0,fmin(100,[prefs integerForKey:@"smoothDetail"]));
 self.separation.doubleValue=fmax(0,fmin(100,[prefs integerForKey:@"smoothSeparation"]));
 self.bridge.doubleValue=fmax(0,fmin(100,[prefs integerForKey:@"smoothBridge"]));
 NSInteger mode=[prefs integerForKey:@"smoothProfile"];[self knobs:nil];
 [self.preset selectItemAtIndex:0];[self profileChanged:nil];
 self.autoEnabled=[prefs boolForKey:@"smoothAuto"];self.autoSwitch.state=self.autoEnabled?NSControlStateValueOn:NSControlStateValueOff;
 self.pending=self.autoEnabled;self.lastAutoOutput=0;self.stableTicks=0;
 [self refreshLogin];
 NSNotificationCenter *nc=NSWorkspace.sharedWorkspace.notificationCenter;
 [nc addObserver:self selector:@selector(willSleep:) name:NSWorkspaceWillSleepNotification object:nil];
 [nc addObserver:self selector:@selector(didWake:) name:NSWorkspaceDidWakeNotification object:nil];
 [self.window makeKeyAndOrderFront:nil];[NSApp activateIgnoringOtherApps:YES];
 [NSTimer scheduledTimerWithTimeInterval:.5 target:self selector:@selector(tick:) userInfo:nil repeats:YES];
}
- (void)refreshLogin{
 SMAppServiceStatus st=SMAppService.mainAppService.status;
 self.loginSwitch.state=(st==SMAppServiceStatusEnabled||st==SMAppServiceStatusRequiresApproval)?NSControlStateValueOn:NSControlStateValueOff;
 self.loginStatus.stringValue=st==SMAppServiceStatusEnabled?@"Login: enabled":st==SMAppServiceStatusRequiresApproval?@"Login: approval required in System Settings":@"Login: not registered";
}
- (void)loginChanged:(id)sender{
 NSError *err=nil;BOOL ok;
 if(self.loginSwitch.state==NSControlStateValueOn)ok=[SMAppService.mainAppService registerAndReturnError:&err];
 else ok=[SMAppService.mainAppService unregisterAndReturnError:&err];
 [self refreshLogin];
 if(!ok&&err)self.loginStatus.stringValue=[NSString stringWithFormat:@"Login: %@",err.localizedDescription];
}
- (void)autoChanged:(id)sender{
 self.autoEnabled=self.autoSwitch.state==NSControlStateValueOn;
 [[NSUserDefaults standardUserDefaults] setBool:self.autoEnabled forKey:@"smoothAuto"];
 self.pending=self.autoEnabled;self.stableTicks=0;self.lastAutoOutput=0;
 if(!self.autoEnabled&&started)[self stopped:@"OFF • Auto processing disabled."];
}
- (void)willSleep:(NSNotification*)n{
 self.sleeping=YES;if(started)[self stopped:@"Standby • sleeping."];
}
- (void)didWake:(NSNotification*)n{
 self.sleeping=NO;self.pending=self.autoEnabled;self.lastAutoOutput=0;self.stableTicks=0;
}
- (void)toggle:(id)sender{
 if(started){
   self.autoEnabled=NO;self.pending=NO;self.autoSwitch.state=NSControlStateValueOff;
   [[NSUserDefaults standardUserDefaults]setBool:NO forKey:@"smoothAuto"];
   [self stopped:@"OFF • Direct Apple audio restored; automatic processing disabled."];return;
 }
 if(sender){self.autoEnabled=YES;self.autoSwitch.state=NSControlStateValueOn;[[NSUserDefaults standardUserDefaults]setBool:YES forKey:@"smoothAuto"];}
 self.button.enabled=NO;
 self.status.stringValue=@"Starting • macOS may ask for System Audio Recording.";
 [self.status displayIfNeeded];
 NSString *error=startAudio(8);
 self.button.enabled=YES;
 if(error){self.status.stringValue=error;self.pending=NO;return;}
 self.pending=NO;
 self.begin=[NSDate date];self.lastFrames=0;self.stalled=0;self.prevGaps=self.prevMisses=self.prevOverloads=0;
 self.button.title=@"Stop / Restore original";self.preset.enabled=YES;self.ab.enabled=YES;self.ab.title=@"A/B • Hear original";
 self.status.stringValue=@"ON • Waiting for live audio.";
}
- (void)compare:(id)sender{
 if(!started)return;
 int orig=!atomic_load(&compareOriginal);
 if(orig)[self updateMatch];
 atomic_store(&compareOriginal,orig);
 self.ab.title=orig?@"A/B • Hear enhanced":@"A/B • Hear original";
 self.status.stringValue=orig?@"A • Original sound (no DSP)":@"B • Enhanced sound";
}
- (void)updateMatch{
 double ratio=atomic_load(&estimateMilli)/1000.;
 BOOL match=self.match.state==NSControlStateValueOn;
 atomic_store(&dryTrimMilli,match?(int)lround(1000*fmin(1.,ratio)):1000);
 atomic_store(&wetTrimMilli,match?(int)lround(1000*fmin(1.,1./fmax(.25,ratio))):1000);
}
- (void)matchChanged:(id)sender{[self updateMatch];}
- (void)knobs:(id)sender{
 atomic_store(&bassPct,(int)lround(self.warm.doubleValue));
 atomic_store(&voicePct,(int)lround(self.detail.doubleValue));
 atomic_store(&spacePct,(int)lround(self.space.doubleValue));
 atomic_store(&detailPct,(int)lround(self.micro.doubleValue));
 atomic_store(&maskPct,(int)lround(self.separation.doubleValue));
 atomic_store(&bridgePct,(int)lround(self.bridge.doubleValue));
 for(int i=0;i<self.valueLabels.count;i++){NSArray *v=@[@(atomic_load(&bassPct)),@(atomic_load(&voicePct)),@(atomic_load(&spacePct)),@(atomic_load(&detailPct)),@(atomic_load(&maskPct)),@(atomic_load(&bridgePct))];self.valueLabels[i].stringValue=[NSString stringWithFormat:@"%@%%",v[i]];}
 self.values.stringValue=@"Personal sound • saved";
 atomic_store(&selectedProfile,8);
 NSUserDefaults *p=[NSUserDefaults standardUserDefaults];
 [p setInteger:atomic_load(&bassPct) forKey:@"smoothBass"];[p setInteger:atomic_load(&voicePct) forKey:@"smoothVoice"];[p setInteger:atomic_load(&spacePct) forKey:@"smoothSpace"];
 [p setInteger:atomic_load(&detailPct) forKey:@"smoothDetail"];[p setInteger:atomic_load(&maskPct) forKey:@"smoothSeparation"];[p setInteger:atomic_load(&bridgePct) forKey:@"smoothBridge"];[p setInteger:8 forKey:@"smoothProfile"];
}
- (void)resetTune:(id)sender{
 self.warm.doubleValue=15;self.detail.doubleValue=119;self.space.doubleValue=114;self.micro.doubleValue=0;self.separation.doubleValue=0;self.bridge.doubleValue=100;
 [self knobs:nil];
}
- (void)profileChanged:(id)sender{
 atomic_store(&selectedProfile,8);
 [[NSUserDefaults standardUserDefaults]setInteger:8 forKey:@"smoothProfile"];
}
- (void)stopped:(NSString*)message{
 stopAudio();self.health.stringValue=@"Route health • off";self.button.title=@"Start processing";self.preset.enabled=YES;self.ab.enabled=NO;self.ab.title=@"A/B • Hear original";self.status.stringValue=message;
}
- (void)tick:(NSTimer*)timer{
 if(++self.loginRefreshTicks>=10){self.loginRefreshTicks=0;[self refreshLogin];}
 if(self.sleeping)return;
 if(!started){
   if(!self.autoEnabled)return;
   AudioObjectID d=defaultOutput();
   if(d!=self.lastAutoOutput){self.lastAutoOutput=d;self.stableTicks=0;self.pending=YES;}
   if(self.pending&&isBuiltInSpeaker(d)&&++self.stableTicks>=3){self.pending=NO;[self toggle:nil];}
   else if(self.pending&&!isBuiltInSpeaker(d))self.status.stringValue=@"Standby • waiting for built-in speakers. Other outputs unchanged.";
   return;
 }
 self.health.stringValue=[NSString stringWithFormat:@"Peak CPU budget %.1f%%  ·  deadline misses %u  ·  sample gaps %u",atomic_load(&maxBudgetPermille)/10.,atomic_load(&deadlineMiss),atomic_load(&sampleGaps)];
 if(defaultOutput()!=speaker){[self stopped:@"Output changed • waiting for built-in speakers."];self.pending=self.autoEnabled;self.lastAutoOutput=0;self.stableTicks=0;return;}
 unsigned int g=atomic_load(&sampleGaps),m=atomic_load(&deadlineMiss),o=atomic_load(&deviceOverloads);
 BOOL burst=(g-self.prevGaps>=3||m-self.prevMisses>=3||o-self.prevOverloads>=3);
 self.prevGaps=g;self.prevMisses=m;self.prevOverloads=o;
 // Isolated discontinuities over hours do not permanently disable a healthy
 // session; a cluster of recent faults still immediately restores direct audio.
 if(burst){[self stopped:@"Audio timing fault • original sound restored. Click Start to retry."];self.pending=NO;return;}
 if(atomic_load(&eng.fault)){[self stopped:@"Unsupported channel layout • original audio restored."];return;}
 unsigned long f=atomic_load(&eng.frames);
 self.stalled=f==self.lastFrames?self.stalled+1:0;self.lastFrames=f;
 if(self.stalled>16){[self stopped:@"No audio callbacks • original audio restored. Check permission."];return;}
 if(atomic_load(&eng.signal))self.status.stringValue=atomic_load(&compareOriginal)?[NSString stringWithFormat:@"A • Original tone • %@ %.1f dB",self.match.state==NSControlStateValueOn?@"matched trim":@"stock level",20*log10(fmax(.001,atomic_load(&dryTrimMilli)/1000.0))]:[NSString stringWithFormat:@"ENHANCED • %@ • Guard %.1f dB",self.preset.titleOfSelectedItem,20*log10(fmax(.001,atomic_load(&guardMilli)/1000.0))];
 else self.status.stringValue=@"ON • Ready for playback (silent).";
}
- (void)applicationWillTerminate:(NSNotification*)notice{stopAudio();}
- (BOOL)applicationShouldTerminateAfterLastWindowClosed:(NSApplication*)sender{return NO;}
- (BOOL)applicationShouldHandleReopen:(NSApplication*)sender hasVisibleWindows:(BOOL)flag{if(self.window.isMiniaturized)[self.window deminiaturize:nil];[self.window makeKeyAndOrderFront:nil];return YES;}
@end
int main(int argc,const char **argv){
 if(argc==2&&!strcmp(argv[1],"--self-test"))return selftest();
 @autoreleasepool{
  NSApplication *a=[NSApplication sharedApplication];a.activationPolicy=NSApplicationActivationPolicyRegular;
  NSMenu *bar=[NSMenu new];NSMenuItem *appItem=[NSMenuItem new];[bar addItem:appItem];
  NSMenu *appMenu=[NSMenu new];[appMenu addItemWithTitle:@"Quit Smooth Studio" action:@selector(terminate:) keyEquivalent:@"q"];appItem.submenu=appMenu; NSMenuItem *winItem=[NSMenuItem new];[bar addItem:winItem];NSMenu *winMenu=[[NSMenu alloc]initWithTitle:@"Window"];[winMenu addItemWithTitle:@"Minimize" action:@selector(performMiniaturize:) keyEquivalent:@"m"];winItem.submenu=winMenu; a.windowsMenu=winMenu;a.mainMenu=bar;
  App *delegate=[App new];a.delegate=delegate;[a run];
 }return 0;
}
