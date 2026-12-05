--  M1 of ADR-0002: bounded interruptible wait channels.
--
--  A wait channel is a fixed array of sleepers guarded by generational
--  tokens, so a stale wake or a stale probe can never hit a recycled slot.
--  The scheduler owns the blocked-state transition; this package only owns
--  the queue and the token lifecycle. Every operation is bounded and
--  allocation free, so it is usable from interrupt and non-interrupt
--  context alike once the caller serialises with its own lock.
with AxiomOS.Types; use AxiomOS.Types;
package AxiomOS.Scheduler.Waits with Preelaborate is
   Max_Waiters : constant := 8;

   type Channel_Id is new U64;
   No_Channel : constant Channel_Id := 0;
   --  Token packs the slot index and the slot generation; zero is never
   --  a valid token, mirroring Job_Id and other generational handles.
   type Token is new U64;
   No_Token : constant Token := 0;

   type Waiter_State is (Empty, Sleeping);
   type Waiter is record
      State : Waiter_State := Empty;
      Generation : U32 := 1;
      Thread : U32 := 0;
   end record;
   type Waiter_Array is array (Positive range 1 .. Max_Waiters) of Waiter;
   type Wait_Channel is limited record
      Entries : Waiter_Array;
      Wake_Count : U64 := 0;
   end record;

   procedure Initialize (Item : in out Wait_Channel);
   --  Enqueue a thread on the channel and return its token. No_Space when
   --  all slots are sleeping; the caller decides whether that means retry
   --  or a busy failure.
   procedure Sleep (Item : in out Wait_Channel; Thread : U32;
                    Value : out Token; Result : out Status);
   --  Wake one sleeper in FIFO order. Stale tokens are rejected with
   --  Bad_Handle and do not consume the wake.
   procedure Wake_One (Item : in out Wait_Channel; Value : Token;
                       Thread : out U32; Result : out Status);
   --  Wake every sleeper whose token is still current. Returns the number
   --  of threads woken; stale tokens are ignored.
   procedure Wake_All (Item : in out Wait_Channel; Count : out Natural);
   --  True when the token still refers to a sleeping slot. A waiter uses
   --  this after being signalled elsewhere to detect a lost wake.
   function Sleeping (Item : Wait_Channel; Value : Token) return Boolean;
   --  Number of currently sleeping threads.
   function Waiters (Item : Wait_Channel) return Natural;
   --  Number of wakeups delivered so far, for diagnostics.
   function Woken (Item : Wait_Channel) return U64 is (Item.Wake_Count);
private
   function Resolve (Item : Wait_Channel; Value : Token) return Natural;
end AxiomOS.Scheduler.Waits;
