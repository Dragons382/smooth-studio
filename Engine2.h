// Studio 2 engine: plain C, no allocation or locks, safe on the audio thread.
//
//   Studio2   the sound itself (tone, bass, width, smoothing, adaptation)
//   Limiter2  lookahead peak limiter with inter-sample detection
//   Bus2      level-matched switching between Original, Classic, Studio A and Studio B
//
// While comparing, every slot is matched to the loudness of the untouched music, so the
// choice is about tone and space and never about which one is louder. In normal
// listening Studio plays as loud as the song allows without distortion.
#ifndef ENGINE2_H
#define ENGINE2_H
#include <math.h>
#include <stdatomic.h>
#include <string.h>

enum { P_FULL, P_WARM, P_VOICE, P_WIDTH, P_SMOOTH, P_AIR, P_ADAPT, P_NIGHT, P_N };
typedef struct { _Atomic int v[P_N]; } Tune2;            // 0..100; Warmth is neutral at 50
enum { S2_BLOCK = 32, L2_MAX = 256, X2_MAX = 32, A2_MAX = 512 };
// The music is held back 5 ms so that every gain has already moved when a hit arrives.
typedef struct { double l[A2_MAX],r[A2_MAX]; int pos,len; } Ahead2;
static void aheadInit(Ahead2 *q,double rate){memset(q,0,sizeof *q);q->len=(int)fmin(A2_MAX-1,lround(.005*rate));}
static inline void ahead(Ahead2 *q,double *l,double *r){
  int rd=(q->pos+A2_MAX-q->len)%A2_MAX; q->l[q->pos]=*l; q->r[q->pos]=*r;
  *l=q->l[rd]; *r=q->r[rd]; q->pos=(q->pos+1)%A2_MAX;
}

// ---------- filters ----------
typedef struct { double a1,a2,a3,m0,m1,m2,s1,s2; } Svf;  // trapezoidal SVF: safe to modulate
enum { K_BELL, K_LOW, K_HIGH, K_LP, K_HP, K_BP };
static void svfSet(Svf *f,int kind,double rate,double hz,double q,double db){
  double A=pow(10,db/40), g=tan(M_PI*fmin(hz,.45*rate)/rate), k=1/q;
  switch(kind){
    case K_BELL: k=1/(q*A); f->m0=1; f->m1=k*(A*A-1); f->m2=0; break;
    case K_LOW:  g/=sqrt(A); f->m0=1; f->m1=k*(A-1); f->m2=A*A-1; break;
    case K_HIGH: g*=sqrt(A); f->m0=A*A; f->m1=k*(1-A)*A; f->m2=1-A*A; break;
    case K_LP:   f->m0=0; f->m1=0; f->m2=1; break;
    case K_HP:   f->m0=1; f->m1=-k; f->m2=-1; break;
    default:     f->m0=0; f->m1=k; f->m2=0;
  }
  f->a1=1/(1+g*(g+k)); f->a2=g*f->a1; f->a3=g*f->a2;
}
static inline double svf(Svf *f,double x){
  double v3=x-f->s2, v1=f->a1*f->s1+f->a2*v3, v2=f->s2+f->a2*f->s1+f->a3*v3;
  f->s1=2*v1-f->s1; f->s2=2*v2-f->s2;
  if(fabs(f->s1)<1e-20)f->s1=0;
  if(fabs(f->s2)<1e-20)f->s2=0;
  return f->m0*x+f->m1*v1+f->m2*v2;
}
static double ema(double seconds,double rate){return 1-exp(-1/(seconds*rate));}
static double clamp2(double x,double lo,double hi){return x<lo?lo:x>hi?hi:x;}
static double ramp2(double x,double lo,double hi){x=clamp2((x-lo)/(hi-lo),0,1);return x*x*(3-2*x);}
static double db2(double power){return 10*log10(power+1e-14);}

// Splits into channels that add back up to exactly the input.
static inline void split4(Svf *f,double x,double *b){for(int i=0;i<3;i++){b[i]=svf(&f[i],x);x-=b[i];}b[3]=x;}

// ---------- the sound ----------
enum { T_LOW, T_BODY, T_BRIDGE, T_PRES, T_HIGH, T_BANDS };
static const double toneHz[T_BANDS]={105,220,900,3000,8500}, toneQ[T_BANDS]={.7,.6,.7,.5,.7};
static const double detectHz[T_BANDS]={75,250,800,2800,8000};
// Typical octave-band balance of released music: about -2 dB per octave, steeper on top.
static const double typical[T_BANDS]={0,-3.3,-6.6,-10.2,-15};
static const double harshHz[2]={3600,7400};
// Peak level relative to the 800 Hz band that ordinary full mixes reach (measured on ten).
static const double harshNormal[2]={3.5,1.5};
// How much each range fades to the ear, beyond the midrange, for every dB the volume goes
// down (from the ISO 226 equal-loudness exponents: 100 Hz, 200 Hz, 8 kHz).
static const double fadeLow=.32, fadeBody=.21, fadeHigh=.08;
#define GIVEBACK (1/1.6180339887)                         // share restored at the default setting
// Channels: bass, body, clarity and air, for the center and the sides separately. The
// splits are 1.618^3 apart.
#define CHANNELS (1/1.6180339887)                         // lifted copy : untouched sound = 1 : 1.618 at most
enum { CH = 4 };
static const double splitHz[CH-1]={200,847,3589};
enum { TEX_BANDS = 3 };
static const double texHz[TEX_BANDS]={300,750,1900};
#ifndef TEXTURE
#define TEXTURE .8                                        // always on; chosen by measuring real mixes
#endif

// Speaker fit: corrections measured on one Mac model with test sweeps and its own
// microphone, so they are used on that model only. Its speakers were about 4 dB weak
// around 400 to 800 Hz, and below about 70 Hz gave more distortion than bass.
static _Atomic int speakerFit;
static const double fitHz=580, fitDb=4/1.6180339887, fitLowHz=42;

typedef struct {
  double rate, p[P_N]; Tune2 *tune; _Atomic int *volumeDb; int count;
  Svf fit[2]; Svf rumble[2], tone[2][T_BANDS], calm[2][2], mud[2];
  Svf detect[2][T_BANDS], detectHarsh[2][2];
  double longPower[T_BANDS], warm, adaptDb[T_BANDS], shortPower[T_BANDS], fillDb[T_BANDS], mudDb, usual[T_BANDS]; Ahead2 wait;
  double harshPower[2], refPower, calmDb[2], total;
  Svf bassLP[2], bassHP, bassOut; double bassEnv, bassAtt, bassRel, bassDrive;
  Svf texIn[2][TEX_BANDS], texOut[2][TEX_BANDS][2], texTop[2]; double texEnv[2][TEX_BANDS], aTexUp, aTexDown, texture;
  Svf chIn[2][CH-1], chOut[2][CH-1]; double channels, chShort[2][CH], chUsual[2][CH];
  double chLift[2][CH], chNow[2][CH], chTrim[2][CH], chDry[2][CH], chWet[2][CH], aGlide;
  double xbuf[X2_MAX]; int xpos; double xHP, xLP, xHPa, xLPa, xg, xDelay;
  double midPower, sidePower, widthTrim, quiet;
  double aLong, aHit, aShort, aUsual, aFillUp, aFillDown, aFast, aRel, aRef, aTotal, aKnob, aSlow, aWidth;
  double curveDb[2][T_BANDS];                             // for the display only
} Studio2;

static void studioControl(Studio2 *e){
  for(int i=0;i<P_N;i++)e->p[i]+=e->aKnob*(atomic_load_explicit(&e->tune->v[i],memory_order_relaxed)/100.-e->p[i]);
  double *p=e->p, warm=2*p[P_WARM]-1, rate=e->rate;
  // Song balance: compare the last several seconds with typical released music and
  // correct only what falls outside a normal spread, at most 3.5 dB per band.
  if(e->warm>.5){
    double b[T_BANDS],mb=0,mt=0;
    for(int i=0;i<T_BANDS;i++){b[i]=db2(e->longPower[i]);mb+=b[i]/T_BANDS;mt+=typical[i]/T_BANDS;}
    for(int i=0;i<T_BANDS;i++){
      double d=(b[i]-mb)-(typical[i]-mt), over=fmax(0,fabs(d)-1.5);
      double want=(d>0?-1:1)*fmin(3.5,.7*over);
      e->adaptDb[i]+=e->aSlow*(want-e->adaptDb[i]);
    }
  }
  // Ears lose bass (and a little treble) as volume drops. Follow the volume keys.
  e->quiet+=e->aKnob*(fmax(0,-atomic_load_explicit(e->volumeDb,memory_order_relaxed)/10.-8)-e->quiet);
  double quiet=e->quiet*p[P_NIGHT], back=2*GIVEBACK*quiet;
  double room=1-ramp2(e->bassEnv,.25,.8);                 // back off before the woofers run out
  double full=p[P_FULL], voice=p[P_VOICE], width=p[P_WIDTH];
  double m[T_BANDS]={
    (6*full+fmin(7,fadeLow*back))*room+2.6*warm, 5.2*full+.6*warm+fmin(5,fadeBody*back), 2.8*voice,
    11*voice-.5*warm, 7*p[P_AIR]+fmin(2,fadeHigh*back)-2.4*warm };
  double s[T_BANDS]={ m[T_LOW], 2*full+.6*warm+fmin(5,fadeBody*back), voice+2.5*width,
    5*voice+7.5*width-.5*warm, m[T_HIGH]+5*width };
  // A small dip in the boxy range. Deeper cuts measured cleaner but thinned out voices.
  e->mudDb=-.2*(full+voice);
  svfSet(&e->mud[0],K_BELL,rate,420,.9,e->mudDb); svfSet(&e->mud[1],K_BELL,rate,420,.9,.4*e->mudDb);
  // Density: hold each band nearer its usual level over the last few seconds, so note
  // tails, quiet words and room sound come up. The 5 ms of lookahead lets the lift get
  // out of the way before each hit lands.
  double dense=fmin(1,full+.03*quiet);
  for(int i=0;i<T_BANDS;i++){
    e->usual[i]+=(e->warm<1?4:1)*e->aUsual*(e->total>3e-6?e->shortPower[i]-e->usual[i]:0);
    int voiced=i==T_BODY||i==T_BRIDGE||i==T_PRES;          // never pull a singer down
    double under=db2(e->usual[i])-db2(e->shortPower[i]);
    double want=e->total>3e-6&&e->warm>.3?clamp2(.5*under,voiced?0:-6,9)*dense:0;
    e->fillDb[i]+=(want<e->fillDb[i]?e->aFillDown:e->aFillUp)*(want-e->fillDb[i]);
  }
  for(int i=0;i<T_BANDS;i++){
    int kind=i==T_LOW?K_LOW:i==T_HIGH?K_HIGH:K_BELL;
    double a=e->adaptDb[i]*p[P_ADAPT]+e->fillDb[i];
    e->curveDb[0][i]=m[i]+a; e->curveDb[1][i]=s[i]+a;
    svfSet(&e->tone[0][i],kind,rate,toneHz[i],toneQ[i],m[i]+a);
    svfSet(&e->tone[1][i],kind,rate,toneHz[i],toneQ[i],s[i]+a);
  }
  // Each channel's quiet moments are lifted on their own, so a loud guitar at the side no
  // longer hides a soft word in the center. A slow trim then returns every channel to
  // its share of the mix: detail changes, the tone and width do not.
  double common=0,weight=0;
  for(int c=0;c<2;c++)for(int i=0;i<CH;i++){
    double now=e->chShort[c][i],*u=&e->chUsual[c][i];
    *u+=(e->warm<1?4:1)*e->aUsual*(e->total>3e-6?now-*u:0);
    double want=e->total>3e-6&&e->warm>.3?e->channels/(1+2*now/(*u+1e-12))*now/(now+1e-8):0;
    e->chLift[c][i]+=(want<e->chLift[c][i]?e->aFillDown:e->aFillUp)*(want-e->chLift[c][i]);
    common+=e->chWet[c][i]; weight+=e->chDry[c][i];
  }
  common=weight>1e-9?common/weight:1;
  for(int c=0;c<2;c++)for(int i=0;i<CH;i++){
    double own=e->chDry[c][i]>1e-9?e->chWet[c][i]/e->chDry[c][i]:common;
    e->chTrim[c][i]+=e->aSlow*(clamp2(sqrt(common/own),.7,1.4)-e->chTrim[c][i]);
  }
  // Smoothness: catch harsh moments (biting guitars, "sss") relative to the rest of the
  // music, so it is just as active on quiet songs and does nothing on mellow ones.
  double sm=p[P_SMOOTH];
  for(int i=0;i<2;i++){
    double over=db2(e->harshPower[i])-db2(e->refPower)-(harshNormal[i]+1+4*(1-sm));
    e->calmDb[i]=e->total>3e-7?-clamp2(.8*over,0,9)*fmin(1,2*sm):0;
    for(int c=0;c<2;c++)svfSet(&e->calm[c][i],K_BELL,rate,harshHz[i],1.3,e->calmDb[i]);
  }
  // Narrow mixes get the full width setting; mixes that are already very wide get less.
  double wide=e->sidePower/(e->midPower+1e-9);
  e->widthTrim+=e->aSlow*((1-.65*ramp2(wide,.25,1))-e->widthTrim);
  e->xg=.6*p[P_WIDTH]*e->widthTrim;
  e->bassDrive=1.1*full*(.45+.55*room);
}
static void studioInit(Studio2 *e,double rate,Tune2 *tune,_Atomic int *volumeDb){
  memset(e,0,sizeof *e); e->rate=rate; e->tune=tune; e->volumeDb=volumeDb; e->widthTrim=1; e->texture=TEXTURE; aheadInit(&e->wait,rate);
  double block=rate/S2_BLOCK;
  e->aLong=ema(6,rate); e->aHit=ema(.0015,rate); e->aShort=ema(.06,rate); e->aUsual=ema(5,block); e->aFillUp=ema(.05,block); e->aFillDown=ema(.002,block); e->aFast=ema(.004,rate); e->aRel=ema(.09,rate); e->aRef=ema(.15,rate);
  e->aTotal=ema(.1,rate); e->aWidth=ema(2,rate); e->aKnob=ema(.05,block); e->aSlow=ema(1.5,block);
  e->bassAtt=ema(.003,rate); e->bassRel=ema(.07,rate); e->aTexUp=ema(.002,rate); e->aTexDown=ema(.06,rate);
  for(int c=0;c<2;c++){
    int fitted=atomic_load(&speakerFit); svfSet(&e->rumble[c],K_HP,rate,fitted?fitLowHz:30,.7,0);
    svfSet(&e->fit[c],K_BELL,rate,fitHz,.8,fitted?fitDb:0);
    for(int i=0;i<T_BANDS;i++)svfSet(&e->detect[c][i],K_BP,rate,detectHz[i],1.2,0);
    for(int i=0;i<2;i++)svfSet(&e->detectHarsh[c][i],K_BP,rate,harshHz[i],1.2,0);
    svfSet(&e->bassLP[c],K_LP,rate,95,.7071,0);           // two in series: 24 dB per octave
    for(int i=0;i<TEX_BANDS;i++){
      svfSet(&e->texIn[c][i],K_BP,rate,texHz[i],.9,0);
      for(int j=0;j<2;j++)svfSet(&e->texOut[c][i][j],K_HP,rate,1.1*texHz[i],.7071,0);
    }
    for(int i=0;i<CH-1;i++){svfSet(&e->chIn[c][i],K_LP,rate,splitHz[i],.7071,0);e->chOut[c][i]=e->chIn[c][i];}
    for(int i=0;i<CH;i++)e->chTrim[c][i]=1;
    svfSet(&e->texTop[c],K_LP,rate,8000,.7071,0);
  }
  e->channels=CHANNELS; e->aGlide=ema(.001,rate);
  svfSet(&e->bassHP,K_HP,rate,72,.7071,0); svfSet(&e->bassOut,K_LP,rate,270,.7071,0);
  // Laptop speakers about 28 cm apart, heard from about 55 cm: each ear hears the
  // far speaker roughly 120 us late. The loop low-pass supplies about half of that, and
  // fades the effect where the head already blocks the leak.
  e->xDelay=fmax(1,56e-6*rate);
  e->xHPa=1-exp(-2*M_PI*260/rate); e->xLPa=1-exp(-2*M_PI*2500/rate);
  for(int i=0;i<P_N;i++)e->p[i]=atomic_load(&tune->v[i])/100.;
  studioControl(e);
}
static inline void studioRender(Studio2 *e,double l,double r,double *ol,double *orr){
  double x[2]={.5*(l+r),.5*(l-r)};
  // Detectors listen to the untouched music so that the knobs never fight them.
  double tot=x[0]*x[0]+x[1]*x[1];
  e->total+=e->aTotal*(tot-e->total);
  int live=e->total>3e-6;                                 // hold through silence and fades
  if(live&&e->warm<1)e->warm+=1/(3*e->rate);
  double al=fmax(e->aLong,live&&e->warm<1?1/(1+3*e->rate*e->warm):0);
  for(int i=0;i<T_BANDS;i++){
    double a=svf(&e->detect[0][i],x[0]),b=svf(&e->detect[1][i],x[1]),w=a*a+b*b;
    if(live)e->longPower[i]+=al*(w-e->longPower[i]);
    e->shortPower[i]+=(w>e->shortPower[i]?e->aHit:e->aShort)*(w-e->shortPower[i]);
    if(i==T_BRIDGE)e->refPower+=e->aRef*(w-e->refPower);
  }
  for(int i=0;i<2;i++){
    double a=svf(&e->detectHarsh[0][i],x[0]),b=svf(&e->detectHarsh[1][i],x[1]),w=a*a+b*b;
    e->harshPower[i]+=(w>e->harshPower[i]?e->aFast:e->aRel)*(w-e->harshPower[i]);
  }
  if(live){e->midPower+=e->aWidth*(x[0]*x[0]-e->midPower);e->sidePower+=e->aWidth*(x[1]*x[1]-e->sidePower);}
  if(++e->count>=S2_BLOCK){e->count=0;studioControl(e);}
  for(int c=0;c<2;c++){
    double b[CH]; split4(e->chIn[c],x[c],b);
    for(int i=0;i<CH;i++){double w=b[i]*b[i],*p=&e->chShort[c][i];*p+=(w>*p?e->aHit:e->aShort)*(w-*p);}
  }
  ahead(&e->wait,&x[0],&x[1]);

  // Bass: rebuild the 2nd and 3rd harmonics of notes too low for small speakers. The
  // steep split keeps voices out, and the shape follows pitch rather than loudness.
  double b=svf(&e->bassLP[1],svf(&e->bassLP[0],x[0])),ab=fabs(b);
  e->bassEnv+=(ab>e->bassEnv?e->bassAtt:e->bassRel)*(ab-e->bassEnv);
  double u=clamp2(b/(1.25*e->bassEnv+.004),-1,1);
  double h=e->bassEnv*(.55*(2*u*u-1)+.35*(4*u*u*u-3*u));
  h=svf(&e->bassOut,svf(&e->bassHP,h))*e->bassDrive;

  for(int c=0;c<2;c++){
    x[c]=svf(&e->fit[c],svf(&e->mud[c],svf(&e->rumble[c],x[c])));
    for(int i=0;i<T_BANDS;i++)x[c]=svf(&e->tone[c][i],x[c]);
  }
  // Texture: soft 2nd and 3rd harmonics, the richness of tape and tubes. Each band makes
  // its own, so a bass line never roughens a voice; the high-pass drops the low rumble
  // that chords would otherwise create. The shape follows pitch rather than loudness.
  double t[2]={x[0]+x[1],x[0]-x[1]};
  for(int c=0;c<2;c++){
    double sum=0;
    for(int i=0;i<TEX_BANDS;i++){
      double y=svf(&e->texIn[c][i],t[c]),ay=fabs(y),*v=&e->texEnv[c][i];
      *v+=(ay>*v?e->aTexUp:e->aTexDown)*(ay-*v);
      double w=clamp2(y/(1.15**v+1e-5),-1,1);
      sum+=svf(&e->texOut[c][i][1],svf(&e->texOut[c][i][0],*v*(.17*(2*w*w-1)+.07*(4*w*w*w-3*w))));
    }
    t[c]=svf(&e->texTop[c],sum)*e->texture;
  }
  x[0]+=.5*(t[0]+t[1]); x[1]+=.5*(t[0]-t[1]);
  for(int c=0;c<2;c++)for(int i=0;i<2;i++)x[c]=svf(&e->calm[c][i],x[c]);
  x[0]+=h;
  if(e->channels>0)for(int c=0;c<2;c++){
    double b[CH],sum=0; split4(e->chOut[c],x[c],b);
    for(int i=0;i<CH;i++){
      double *g=&e->chNow[c][i],y; *g+=e->aGlide*((1+e->chLift[c][i])*e->chTrim[c][i]-1-*g);
      y=b[i]*(1+e->chLift[c][i]);
      if(live){e->chDry[c][i]+=e->aLong*(b[i]*b[i]-e->chDry[c][i]);e->chWet[c][i]+=e->aLong*(y*y-e->chWet[c][i]);}
      sum+=*g*b[i];
    }
    x[c]+=sum;                                            // recombine with the untouched sound
  }
  // Width: cancel the sound that leaks from each speaker to the opposite ear. In
  // mid/side form that is a short recursive echo on the side channel; the center,
  // and so every lead vocal, passes through untouched.
  double pos=e->xpos-e->xDelay; if(pos<0)pos+=X2_MAX;
  int i0=(int)pos; double fr=pos-i0, d=e->xbuf[i0]*(1-fr)+e->xbuf[(i0+1)%X2_MAX]*fr;
  e->xLP+=e->xLPa*(d-e->xLP); e->xHP+=e->xHPa*(e->xLP-e->xHP);
  x[1]+=e->xg*(e->xLP-e->xHP);
  e->xbuf[e->xpos]=x[1]; e->xpos=(e->xpos+1)%X2_MAX;
  *ol=x[0]+x[1]; *orr=x[0]-x[1];
}

// ---------- limiter ----------
typedef struct {
  double dl[L2_MAX],dr[L2_MAX],box[L2_MAX],val[L2_MAX]; long idx[L2_MAX];
  int D,B,head,size; long n; double sum,rel,release,ceiling,gain,avgDb,aAvg,hist[2][8];
} Limiter2;
static void limInit(Limiter2 *q,double rate){
  memset(q,0,sizeof *q); q->D=(int)lround(.002*rate); if(q->D>L2_MAX-2)q->D=L2_MAX-2;
  q->B=q->D-3; q->sum=q->B; for(int i=0;i<L2_MAX;i++)q->box[i]=1;
  q->rel=q->gain=1; q->release=ema(.08,rate); q->ceiling=.97; q->aAvg=ema(1.5,rate);
}
static inline double limHalf(double *h,double x){         // value halfway between samples
  memmove(h,h+1,7*sizeof *h); h[7]=x;
  return .6169*(h[3]+h[4])-.1615*(h[2]+h[5])+.0565*(h[1]+h[6])-.0119*(h[0]+h[7]);
}
static inline void limRender(Limiter2 *q,double l,double r,double *ol,double *orr){
  double pk=fmax(fmax(fabs(l),fabs(r)),fmax(fabs(limHalf(q->hist[0],l)),fabs(limHalf(q->hist[1],r))));
  double need=pk>q->ceiling?q->ceiling/pk:1;
  // Smallest gain needed anywhere in the lookahead window, then a gradual ramp to it.
  while(q->size&&q->val[(q->head+q->size-1)%L2_MAX]>=need)q->size--;
  int at=(q->head+q->size++)%L2_MAX; q->val[at]=need; q->idx[at]=q->n;
  if(q->idx[q->head]<q->n-q->D){q->head=(q->head+1)%L2_MAX;q->size--;}
  double low=q->val[q->head];
  q->rel=fmin(low,q->rel+q->release*(low-q->rel));
  int w=(int)(q->n%q->B); q->sum+=q->rel-q->box[w]; q->box[w]=q->rel;
  if(w==0){q->sum=0;for(int i=0;i<q->B;i++)q->sum+=q->box[i];}   // no rounding drift
  q->gain=q->sum/q->B;
  int wr=(int)(q->n%L2_MAX), rd=(int)((q->n+L2_MAX-q->D)%L2_MAX);
  q->dl[wr]=l; q->dr[wr]=r; q->n++;
  q->avgDb+=q->aAvg*((q->gain<.9999?-20*log10(q->gain):0)-q->avgDb);
  *ol=clamp2(q->dl[rd]*q->gain,-1,1); *orr=clamp2(q->dr[rd]*q->gain,-1,1);
}

// ---------- level-matched switching ----------
enum { SLOT_ORIGINAL, SLOT_CLASSIC, SLOT_A, SLOT_B, SLOTS };
typedef struct { Svf k[2][2]; double dry,wet,gain,level; Limiter2 lim; } Lane2;
typedef void (*ClassicFn)(void *ctx,double l,double r,double *ol,double *orr);
typedef struct {
  double rate,w[SLOTS],aFade,aPower,aGain,aLevel,easeDb,driveDb; int count;
  Svf kDry[2][2]; Ahead2 wait; Lane2 lane[SLOTS]; Studio2 a,b;
  ClassicFn classic; void *classicCtx;
  _Atomic int active,matched; _Atomic unsigned armed,reset;       // written by the interface
} Bus2;
static void kInit(Svf f[2],double rate){                  // ITU-R BS.1770 K-weighting
  memset(f,0,2*sizeof *f);
  svfSet(&f[0],K_HIGH,rate,1500,.7071,4); svfSet(&f[1],K_HP,rate,38.1,.5,0);
}
static void busInit(Bus2 *q,double rate,Tune2 *ta,Tune2 *tb,_Atomic int *vol,ClassicFn fn,void *ctx){
  int act=atomic_load(&q->active),matched=atomic_load(&q->matched);
  memset(q,0,sizeof *q); atomic_store(&q->active,act); atomic_store(&q->matched,matched);
  aheadInit(&q->wait,rate); q->rate=rate; q->classic=fn; q->classicCtx=ctx; q->w[act]=1;
  q->aFade=ema(.012,rate); q->aPower=ema(3,rate); q->aGain=ema(.25,rate); q->aLevel=ema(.08,rate);
  q->easeDb=-1.5; q->driveDb=3; atomic_store(&q->armed,1u<<act);
  studioInit(&q->a,rate,ta,vol); studioInit(&q->b,rate,tb,vol);
  for(int c=0;c<2;c++)kInit(q->kDry[c],rate);
  for(int s=0;s<SLOTS;s++){q->lane[s].gain=q->lane[s].level=1;limInit(&q->lane[s].lim,rate);for(int c=0;c<2;c++)kInit(q->lane[s].k[c],rate);}
}
static inline void busRender(Bus2 *q,double l,double r,double *ol,double *orr){
  if(!isfinite(l))l=0;
  if(!isfinite(r))r=0;
  int act=atomic_load_explicit(&q->active,memory_order_relaxed);
  unsigned armed=atomic_load_explicit(&q->armed,memory_order_relaxed)|1u<<act;
  if(q->count==0){unsigned rs=atomic_exchange_explicit(&q->reset,0,memory_order_relaxed);
    for(int s=0;s<SLOTS;s++)if(rs>>s&1)q->lane[s].dry=q->lane[s].wet=0;}
  double a=svf(&q->kDry[0][1],svf(&q->kDry[0][0],l)),b=svf(&q->kDry[1][1],svf(&q->kDry[1][0],r)),dry=a*a+b*b;
  int matched=atomic_load_explicit(&q->matched,memory_order_relaxed);
  double relief=pow(10,(matched?q->easeDb:q->driveDb)/20);
  double L=0,R=0,sum=0,worst=0,wl=l,wr=r; ahead(&q->wait,&wl,&wr);
  for(int s=0;s<SLOTS;s++){
    q->w[s]+=q->aFade*((s==act)-q->w[s]); if(s!=act&&q->w[s]<1e-5)q->w[s]=0;
    if(!(armed>>s&1)&&q->w[s]==0)continue;
    Lane2 *n=&q->lane[s]; double x=wl,y=wr;
    if(s==SLOT_CLASSIC)q->classic(q->classicCtx,wl,wr,&x,&y);
    else if(s==SLOT_A)studioRender(&q->a,l,r,&x,&y);
    else if(s==SLOT_B)studioRender(&q->b,l,r,&x,&y);
    if(s!=SLOT_ORIGINAL){
      double u=svf(&n->k[0][1],svf(&n->k[0][0],x)),v=svf(&n->k[1][1],svf(&n->k[1][0],y));
      n->dry+=q->aPower*(dry-n->dry); n->wet+=q->aPower*(u*u+v*v-n->wet);
      if(n->dry>1e-10&&n->wet>1e-10)n->gain+=q->aGain*(clamp2(sqrt(n->dry/n->wet),.3,1.6)-n->gain);
    }
    int own=s==SLOT_A||s==SLOT_B;                         // outside a comparison only Studio is adjusted
    n->level+=q->aLevel*((matched||own?n->gain*relief:1)-n->level);
    limRender(&n->lim,x*n->level,y*n->level,&x,&y);
    if(matched||s==SLOT_A)worst=fmax(worst,n->lim.avgDb);
    L+=q->w[s]*x; R+=q->w[s]*y; sum+=q->w[s];
  }
  // Loud masters leave no room for any boost. Rather than squash them, ease the level
  // down slowly: all slots together while comparing, otherwise just enough that the
  // limiter stays gentle: .4 dB on average, and it lets go quickly after each peak.
  if(++q->count>=S2_BLOCK){
    double dt=S2_BLOCK/q->rate, allow=matched?.12:.4; q->count=0;
    double *db=matched?&q->easeDb:&q->driveDb;
    *db=clamp2(*db+dt*(worst>allow?-2.5*fmin(worst-allow,1.5):matched?.04:.25*fmin(1,(allow-worst)/.15)),-7,matched?0:6);
  }
  *ol=L/sum; *orr=R/sum;
}
#endif
