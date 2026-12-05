package body AxiomOS.Scheduler.EEVDF is
   use type U64, U32, I64, Entity_Id;

   function Resolve (State : Manager; Id : Entity_Id) return Natural is
      Slot : constant U64 := U64 (Id) mod 256;
   begin
      if Slot = 0 or else Slot > Max_Entities or else
        State.Entries (Natural (Slot)).State = Empty or else
        U64 (State.Entries (Natural (Slot)).Generation) /=
          U64 (Id) / 256
      then
         return 0;
      end if;
      return Natural (Slot);
   end Resolve;

   --  Virtual time one tick advances the entity's runtime: heavier weights
   --  move slower. Never zero, so bounded entities always progress.
   function Advance (Weight : U32) return U64 is
     (U64'max (1, Weight_Unit / U64'max (1, U64 (Weight))));

   function Deadline (State : Manager; Id : Entity_Id) return U64 is
      Slot : constant Natural := Resolve (State, Id);
   begin
      if Slot = 0 then return 0; end if;
      declare
         E : Entity renames State.Entries (Slot);
      begin
         return E.Virtual_Runtime +
           U64 (E.Slice) * U64'max (1, Weight_Unit / U64'max (1, U64 (E.Weight)));
      end;
   end Deadline;

   procedure Initialize (State : in out Manager) is
   begin
      for E of State.Entries loop
         E := (State => Empty, Generation => 1, Weight => Weight_Unit,
               Virtual_Runtime => 0, Slice => Default_Slice,
               Round_End => 0);
      end loop;
      State.Clock := 0;
      State.Last := No_Entity;
      State.Occupied := 0;
   end Initialize;

   procedure Enqueue (State : in out Manager; Weight, Slice : U32;
                      Id : out Entity_Id; Result : out Status; Credit : U64 := 0) is
   begin
      Id := No_Entity;
      Result := Invalid_Argument;
      if Weight = 0 or else Slice = 0 then return; end if;
      for I in State.Entries'Range loop
         if State.Entries (I).State = Empty and then
           State.Entries (I).Generation /= 0
         then
            declare
               Generation : constant U32 :=
                 State.Entries (I).Generation;
            begin
               State.Entries (I) :=
                 (State => Queued, Generation => Generation,
                  Weight => Weight, Virtual_Runtime => State.Clock - U64'Min (State.Clock, Credit),
                  Slice => Slice, Round_End => 0);
               Id := Entity_Id (U64 (Generation) * 256 + U64 (I));
               State.Occupied := State.Occupied + 1;
               Result := Success;
               return;
            end;
         end if;
      end loop;
      Result := No_Space;
   end Enqueue;

   procedure Remove (State : in out Manager; Id : Entity_Id;
                     Result : out Status) is
      Slot : constant Natural := Resolve (State, Id);
   begin
      Result := Bad_Handle;
      if Slot = 0 then return; end if;
      State.Entries (Slot).State := Empty;
      State.Occupied := State.Occupied - 1;
      State.Entries (Slot).Generation :=
        State.Entries (Slot).Generation + 1;
      if State.Last = Id then State.Last := No_Entity; end if;
      Result := Success;
   end Remove;

   procedure Tick (State : in out Manager) is
      Slot : constant Natural := Resolve (State, State.Last);
      Step : U64;
   begin
      if Slot = 0 then return; end if; -- idle: virtual time pauses
      declare
         E : Entity renames State.Entries (Slot);
      begin
         Step := Advance (E.Weight);
         E.Virtual_Runtime := E.Virtual_Runtime + Step;
         State.Clock := State.Clock + Step;
         --  Yield once the round's frozen deadline is reached; the entity
         --  stays queued and can be re-picked if still eligible.
         if E.Virtual_Runtime >= E.Round_End then
            E.State := Queued;
            State.Last := No_Entity;
         end if;
      end;
   end Tick;

   procedure Pick (State : in out Manager; Id : out Entity_Id;
                   Result : out Status; Yield_Running : Boolean := False) is
      Best : Natural := 0;
      Best_Deadline : U64 := U64'Last;
      Best_V : U64 := U64'Last;
      Lag : I64;
      Active_Slot : Natural := Resolve (State, State.Last);
      Running_Deadline : U64 := U64'Last;
   begin
      Id := No_Entity;
      Result := Not_Found;
      if Active_Slot /= 0 then
         Running_Deadline := Deadline (State, State.Last);
      end if;
      for I in State.Entries'Range loop
         declare
            E : Entity renames State.Entries (I);
         begin
            if E.State = Queued then
               if E.Virtual_Runtime <= State.Clock then
                  Lag := I64 (State.Clock - E.Virtual_Runtime);
               else
                  Lag := -I64 (E.Virtual_Runtime - State.Clock);
               end if;
               if Lag >= 0 then
                  declare
                     D : constant U64 := Deadline (State, Entity_Id
                       (U64 (E.Generation) * 256 + U64 (I)));
                  begin
                     if D < Best_Deadline or else
                       (D = Best_Deadline and then
                        E.Virtual_Runtime < Best_V)
                     then
                        Best := I;
                        Best_Deadline := D;
                        Best_V := E.Virtual_Runtime;
                        Result := Success;
                     end if;
                  end;
               elsif Result = Not_Found then
                  Result := Would_Block;
               end if;
            end if;
         end;
      end loop;
      if Best = 0 then
         if Active_Slot /= 0 then
            --  Nothing eligible competes: the running entity keeps the CPU.
            Id := State.Last;
            Result := Success;
         end if;
         return;
      end if;
      --  Preempt only when a queued entity's deadline beats the running
      --  one's; otherwise the running entity continues its round.
      if Active_Slot /= 0 and then not Yield_Running and then Running_Deadline <= Best_Deadline then
         Id := State.Last;
         return;
      end if;
      if Active_Slot /= 0 then
         State.Entries (Active_Slot).State := Queued;
      end if;
      State.Entries (Best).State := Running;
      State.Entries (Best).Round_End :=
        Deadline (State, Entity_Id (U64 (State.Entries (Best).Generation) *
                                    256 + U64 (Best)));
      State.Last := Entity_Id (U64 (State.Entries (Best).Generation) * 256 +
                               U64 (Best));
      Id := State.Last;
   end Pick;

   function Lag (State : Manager; Id : Entity_Id) return I64 is
      Slot : constant Natural := Resolve (State, Id);
   begin
      if Slot = 0 then return 0; end if;
      if State.Entries (Slot).Virtual_Runtime <= State.Clock then
         return I64 (State.Clock -
                     State.Entries (Slot).Virtual_Runtime);
      else
         return -I64 (State.Entries (Slot).Virtual_Runtime -
                      State.Clock);
      end if;
   end Lag;

   function Count (State : Manager) return Natural is (State.Occupied);
end AxiomOS.Scheduler.EEVDF;
