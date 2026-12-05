with Ada.Text_IO;
with AxiomOS.Types; use AxiomOS.Types;
with AxiomOS.Scheduler.Waits;
package body Test_Waits is
   use AxiomOS;
   use AxiomOS.Scheduler.Waits;
   use type U64, U32, Token;

   procedure Run is
      Item : Wait_Channel;
      A, B, C, Recycled : Token;
      Thread : U32;
      Count : Natural;
      S : Status;
   begin
      Initialize (Item);
      pragma Assert (Waiters (Item) = 0);
      pragma Assert (Woken (Item) = 0);

      --  FIFO sleep order; thread 0 is not a valid sleeper.
      Sleep (Item, 0, A, S);
      pragma Assert (S = Invalid_Argument and A = No_Token);
      Sleep (Item, 11, A, S);
      pragma Assert (S = Success and A /= No_Token);
      Sleep (Item, 22, B, S);
      pragma Assert (S = Success and B /= A);
      Sleep (Item, 33, C, S);
      pragma Assert (S = Success);
      pragma Assert (Waiters (Item) = 3);
      pragma Assert (Sleeping (Item, A));

      --  Wake one consumes the oldest sleeper.
      Wake_One (Item, A, Thread, S);
      pragma Assert (S = Success and Thread = 11);
      pragma Assert (not Sleeping (Item, A));
      pragma Assert (Waiters (Item) = 2 and Woken (Item) = 1);

      --  The stale token must not wake a recycled or wrong slot.
      Wake_One (Item, A, Thread, S);
      pragma Assert (S = Bad_Handle and Thread = 0);
      Wake_All (Item, Count);
      pragma Assert (Count = 2 and Woken (Item) = 3);
      Wake_All (Item, Count);
      pragma Assert (Count = 0);

      --  Slots are reusable and generations disambiguate the old tokens.
      Sleep (Item, 44, Recycled, S);
      pragma Assert (S = Success and Recycled /= A);
      pragma Assert (Sleeping (Item, Recycled));
      pragma Assert (not Sleeping (Item, B));
      Wake_One (Item, B, Thread, S);
      pragma Assert (S = Bad_Handle);
      Wake_One (Item, Recycled, Thread, S);
      pragma Assert (S = Success and Thread = 44);

      --  Exhausting the bounded table is a definite No_Space.
      for I in 1 .. Max_Waiters loop
         Sleep (Item, U32 (I), A, S);
         pragma Assert (S = Success);
      end loop;
      Sleep (Item, 99, A, S);
      pragma Assert (S = No_Space and A = No_Token);
      Ada.Text_IO.Put_Line
        ("PASS wait channels: FIFO, stale tokens, wake all, bounds");
   end Run;
end Test_Waits;
