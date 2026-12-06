package body AxiomOS.Sync is
   use type U32, U64;

   function Load (Address : U64) return U32 is
   begin
      --  Compare_Exchange with any expectation returns the current word
      --  atomically; the store side never fires.
      return Compare_Exchange (Address, 0, 0);
   end Load;

   procedure Initialize (Lock : out Spinlock) is
   begin
      Lock.Ticket := 0;
      Lock.Grant := 0;
      Lock.Saved := 0;
   end Initialize;

   procedure Acquire (Lock : in out Spinlock) is
      Saved : U64 := 0;
      Mine : U32;
   begin
      Protect_Spin (Saved);
      Mine := Fetch_Add (Number (Lock.Ticket'Address), 1);
      while Load (Number (Lock.Grant'Address)) /= Mine loop
         Pause;
      end loop;
      Lock.Saved := Saved;
   end Acquire;

   procedure Release (Lock : in out Spinlock) is
      Current : constant U32 := Load (Number (Lock.Grant'Address));
      Saved : constant U64 := Lock.Saved;
      Unused : U32;
      pragma Unreferenced (Unused);
   begin
      Unused := Compare_Exchange (Number (Lock.Grant'Address), Current, Current + 1);
      Unprotect_Spin (Saved);
   end Release;

   procedure Acquire (Lock : in out Mutex; Owner : U64; Result : out Status) is
   begin
      loop
         Result := Try_Acquire (Lock, Owner);
         exit when Result /= Would_Block;
         Pause;
      end loop;
   end Acquire;

   function Try_Acquire (Lock : in out Mutex; Owner : U64) return Status is
      Previous : U32;
   begin
      if Owner = No_Owner or else Owner > U64 (U32'Last) then
         return Invalid_Argument;
      end if;
      Previous := Compare_Exchange (Number (Lock.Owner'Address), 0, U32 (Owner));
      if Previous = 0 then return Success;
      elsif U64 (Previous) = Owner then return Invalid_Argument;
      else return Would_Block; end if;
   end Try_Acquire;

   procedure Release (Lock : in out Mutex; Owner : U64; Result : out Status) is
   begin
      Result := Permission_Denied;
      if Owner = No_Owner or else Owner > U64 (U32'Last) then return; end if;
      if Compare_Exchange (Number (Lock.Owner'Address), U32 (Owner), 0) = U32 (Owner) then
         Result := Success;
      end if;
   end Release;

   procedure Initialize (Sema : out Semaphore; Initial, Maximum : U32) is
      Clamped : constant U32 := (if Initial > Maximum then Maximum else Initial);
      Unused : U32;
      pragma Unreferenced (Unused);
   begin
      Sema.Maximum := Maximum;
      --  The count word must start at zero (fresh or drained object);
      --  publishing through the atomic interface keeps the backing word and
      --  any injected substitute consistent.
      Unused := Compare_Exchange (Number (Sema.Count'Address), 0, Clamped);
   end Initialize;

   procedure Up (Sema : in out Semaphore; Result : out Status) is
      Current, Unused : U32;
      pragma Unreferenced (Unused);
   begin
      loop
         Current := Load (Number (Sema.Count'Address));
         if Current = Sema.Maximum then
            Result := No_Space;
            return;
         end if;
         Unused := Compare_Exchange (Number (Sema.Count'Address), Current, Current + 1);
         if Unused = Current then
            Result := Success;
            return;
         end if;
         Pause;
      end loop;
   end Up;

   function Try_Down (Sema : in out Semaphore) return Status is
      Current, Unused : U32;
   begin
      loop
         Current := Load (Number (Sema.Count'Address));
         if Current = 0 then
            return Would_Block;
         end if;
         Unused := Compare_Exchange (Number (Sema.Count'Address), Current, Current - 1);
         if Unused = Current then
            return Success;
         end if;
         Pause;
      end loop;
   end Try_Down;

   procedure Down (Sema : in out Semaphore) is
   begin
      while Try_Down (Sema) = Would_Block loop
         Pause;
      end loop;
   end Down;
end AxiomOS.Sync;
