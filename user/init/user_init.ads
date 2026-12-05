with Sysapi;
package User_Init is
   procedure Main (Argument : Sysapi.Word) with Export, Convention => C, External_Name => "user_entry", No_Return;
end User_Init;
